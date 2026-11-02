-- Schemes / incentive programs, created on the Console's Schemes page
-- (src/pages/Schemes/SchemesPage.jsx) and shown to the Dealers they are for
-- on the Dealer Portal (src/pages/DealerPortal/DealerSchemes.jsx).
--
-- audience = 'ALL'      -> every Dealer sees it
-- audience = 'SELECTED' -> only the Dealers listed in scheme_dealers
--
-- Status (Upcoming / Active / Expired) is not stored; the app works it out
-- from start_date and end_date, so it never goes stale.
--
-- Unlike profiles, these tables are read and written straight from the
-- browser: the policies below are the security boundary.
create table public.schemes (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) > 0),
  type text not null,
  start_date date not null,
  end_date date not null,
  -- Purchase value a Dealer must reach in the scheme period, in Rs Lacs.
  purchase_target numeric(12, 2) not null check (purchase_target > 0),
  -- Incentive, as % of purchase value, once the target is reached.
  incentive_rate numeric(5, 2) not null check (incentive_rate > 0 and incentive_rate <= 100),
  -- Optional note shown to Dealers under the scheme rule.
  note text,
  audience text not null default 'ALL' check (audience in ('ALL', 'SELECTED')),
  created_by uuid references public.profiles (id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint schemes_dates_check check (end_date >= start_date)
);

create table public.scheme_dealers (
  scheme_id uuid not null references public.schemes (id) on delete cascade,
  dealer_code text not null references public.dealer_directory (customer_code) on delete cascade,
  primary key (scheme_id, dealer_code)
);

create index idx_scheme_dealers_dealer_code on public.scheme_dealers (dealer_code);

create trigger schemes_set_updated_at
  before update on public.schemes
  for each row execute function public.set_updated_at();

-- True for a SUPERADMIN, or an ADMIN (Employees included) granted the
-- `schemes` feature. security definer so it can read profiles regardless of
-- the caller's own RLS, same as current_dealer_code().
create function public.can_manage_schemes()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.profiles
    where id = auth.uid()
      and status = 'ACTIVE'
      and (role = 'SUPERADMIN' or (role = 'ADMIN' and permissions ? 'schemes'))
  )
$$;

revoke all on function public.can_manage_schemes() from public;
grant execute on function public.can_manage_schemes() to authenticated;

alter table public.schemes enable row level security;
alter table public.scheme_dealers enable row level security;

create policy "schemes_select"
  on public.schemes for select
  to authenticated
  using (
    public.can_manage_schemes()
    or (
      public.current_dealer_code() is not null
      and (
        audience = 'ALL'
        or exists (
          select 1 from public.scheme_dealers sd
          where sd.scheme_id = schemes.id and sd.dealer_code = public.current_dealer_code()
        )
      )
    )
  );

create policy "schemes_write"
  on public.schemes for all
  to authenticated
  using (public.can_manage_schemes())
  with check (public.can_manage_schemes());

create policy "scheme_dealers_select"
  on public.scheme_dealers for select
  to authenticated
  using (public.can_manage_schemes() or dealer_code = public.current_dealer_code());

create policy "scheme_dealers_write"
  on public.scheme_dealers for all
  to authenticated
  using (public.can_manage_schemes())
  with check (public.can_manage_schemes());

-- Creates a scheme and its Dealer list in one transaction, so a failed
-- Dealer insert never leaves a half-made scheme. security invoker: the
-- policies above still decide whether the caller may do this.
create function public.create_scheme(scheme jsonb, dealer_codes text[] default '{}')
returns uuid
language plpgsql
security invoker
set search_path = public
as $$
declare
  new_id uuid;
begin
  insert into public.schemes (name, type, start_date, end_date, purchase_target, incentive_rate, note, audience)
  values (
    trim(scheme ->> 'name'),
    scheme ->> 'type',
    (scheme ->> 'start_date')::date,
    (scheme ->> 'end_date')::date,
    (scheme ->> 'purchase_target')::numeric,
    (scheme ->> 'incentive_rate')::numeric,
    nullif(trim(coalesce(scheme ->> 'note', '')), ''),
    coalesce(scheme ->> 'audience', 'ALL')
  )
  returning id into new_id;

  if coalesce(scheme ->> 'audience', 'ALL') = 'SELECTED' then
    if coalesce(array_length(dealer_codes, 1), 0) = 0 then
      raise exception 'Pick at least one dealer for this scheme.';
    end if;
    insert into public.scheme_dealers (scheme_id, dealer_code)
    select new_id, code from unnest(dealer_codes) as code
    on conflict do nothing;
  end if;

  return new_id;
end;
$$;

grant execute on function public.create_scheme(jsonb, text[]) to authenticated;
