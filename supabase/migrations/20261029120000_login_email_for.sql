-- Lets an Employee sign in with the work email stored on their profile.
--
-- An Employee made from the Excel sheet has an Auth login of the form
-- e1024@employees.duroply.local; the work email is kept only in
-- profiles.email. The login page calls this with whatever the person typed and
-- signs in with the address it returns. It runs before sign-in, so it is open
-- to `anon`, and it gives back only the login address of an ACTIVE Admin or
-- Super Admin (never a Dealer). No password is involved here: the sign-in that
-- follows still needs the right password.
--
-- Trade-off: anyone can ask "does this work email have a login?" and learn the
-- internal login address (which contains the Employee ID). That is the price
-- of email sign-in; the password still protects the account.

create or replace function public.login_email_for(identifier text)
returns text
language sql
stable
security definer
set search_path = public, auth
as $$
  select u.email
  from public.profiles p
  join auth.users u on u.id = p.id
  where lower(p.email) = lower(trim(identifier))
    and p.role in ('ADMIN', 'SUPERADMIN')
    and p.status = 'ACTIVE'
  limit 1
$$;

revoke all on function public.login_email_for(text) from public;
grant execute on function public.login_email_for(text) to anon, authenticated;
