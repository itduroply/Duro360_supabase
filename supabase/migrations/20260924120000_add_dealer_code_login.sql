-- Dealers sign in with their Dealer Code (e.g. C30001) instead of an email.
--
-- Supabase Auth still needs an email per login, so a Dealer's auth.users row
-- gets a fixed internal address built from the code:
--   C30001  ->  c30001@dealers.duroply.local
-- The Dealer never sees or types it -- the login form turns a code into this
-- address (src/utils/dealerLogin.js), and the manage-users Edge Function
-- builds the same address when a Super Admin creates the login. Keep the
-- domain in sync in both places. This also means a Dealer's login never
-- depends on the email in customer_master, which is sometimes missing or
-- shared between Dealers.
--
-- profiles.dealer_code is the link from a login to its Dealer master row in
-- dealer_directory. The old dealer_id column (uuid) was never used and can't
-- hold a code like C30001, so it's dropped.
alter table public.profiles drop column if exists dealer_id;

alter table public.profiles
  add column if not exists dealer_code text unique;

alter table public.profiles
  add constraint profiles_dealer_code_role_check
  check (dealer_code is null or role = 'DEALER');

-- The signed-in Dealer's code, for RLS policies on any table that holds
-- per-Dealer rows (orders, invoices, ...). security definer so it can read
-- profiles regardless of the caller's own RLS; returns null for non-Dealers
-- and for inactive logins, so those policies match nothing.
create function public.current_dealer_code()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select dealer_code
  from public.profiles
  where id = auth.uid()
    and role = 'DEALER'
    and status = 'ACTIVE'
$$;

revoke all on function public.current_dealer_code() from public;
grant execute on function public.current_dealer_code() to authenticated;

-- A Dealer can read their own master row (Profile page). Every other read of
-- dealer_directory still goes through the manage-users Edge Function.
create policy "dealer_directory_select_own"
  on public.dealer_directory for select
  to authenticated
  using (customer_code = public.current_dealer_code());
