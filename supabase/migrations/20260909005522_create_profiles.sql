-- Login identity (email + password) lives entirely in Supabase Auth's
-- built-in auth.users table -- we never store or check passwords ourselves.
-- This table holds everything else about a user, one row per auth.users row,
-- linked by id. Today only ADMIN rows are created here; DEALER/VENDOR rows
-- (and their dealer_id/vendor_id links) come later once the dealer/vendor
-- master tables exist in this project.

create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text not null unique,
  name text not null,
  mobile_number text,
  role text not null default 'ADMIN' check (role in ('ADMIN', 'DEALER', 'VENDOR')),
  dealer_id uuid,
  vendor_id uuid,
  status text not null default 'ACTIVE' check (status in ('ACTIVE', 'INACTIVE')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index idx_profiles_role on public.profiles (role);

alter table public.profiles enable row level security;

-- A logged-in user can read (and update their own name/mobile on) their own
-- row. All other access (creating users, reading other users' rows) goes
-- through the service-role key from trusted server-side code only -- RLS
-- has no policy allowing that from the browser, by design.
create policy "profiles_select_own"
  on public.profiles for select
  using (auth.uid() = id);

create policy "profiles_update_own"
  on public.profiles for update
  using (auth.uid() = id)
  with check (auth.uid() = id);

create function public.set_updated_at()
returns trigger as $$
begin
  new.updated_at = now();
  return new;
end;
$$ language plpgsql;

create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();
