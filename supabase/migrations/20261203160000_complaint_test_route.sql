-- TEST ROUTING (temporary). Lets a Super Admin choose, by hand, who the approvers are for
-- the complaints filed by one test person, so mail and routing for a test reach only those
-- people. The reporting line decided by HR is not changed. Delete this table (and run
-- "Clear" on the page) when testing is over.
--
--   role  FILER (the test filer, also the Coordinator for the test), L1, L2, L3, L4,
--         FACTORY, ACCOUNTS
--
-- Only complaints whose filer is the FILER row are affected. Everyone else routes as before.
--
--   complaint_test_route_get()        Super Admin: the rows, with names and emails
--   complaint_test_route_save(p)      Super Admin: p = { "FILER": uuid, "L1": uuid, ... }, replaces all
--   complaint_test_route_clear()      Super Admin: removes every row (test routing off)
--   complaint_test_mail_to(id, stage, level)
--                                     for the mail code (service role): null when the complaint
--                                     is a normal one, else the only emails the mail may go to
--
-- Needs 20261130130000_complaint_level1_direct_manager.sql applied first.

create table if not exists public.complaint_test_route (
  role text primary key check (role in ('FILER', 'L1', 'L2', 'L3', 'L4', 'FACTORY', 'ACCOUNTS')),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  updated_at timestamptz not null default now()
);
alter table public.complaint_test_route enable row level security;
-- No policy on purpose: only the functions below read or write it.

create or replace function public.complaint_test_is_superadmin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE')
$$;
revoke all on function public.complaint_test_is_superadmin() from public, anon;
grant execute on function public.complaint_test_is_superadmin() to authenticated;

create or replace function public.complaint_test_route_get()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.complaint_test_is_superadmin() then raise exception 'Only the Super Admin can open this.'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('role', t.role, 'profileId', p.id, 'name', p.name, 'email', p.email, 'employeeId', p.employee_id) order by t.role)
    from public.complaint_test_route t join public.profiles p on p.id = t.profile_id
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.complaint_test_route_get() from public, anon;
grant execute on function public.complaint_test_route_get() to authenticated;

create or replace function public.complaint_test_route_save(p jsonb)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  k text;
  v text;
begin
  if not public.complaint_test_is_superadmin() then raise exception 'Only the Super Admin can change this.'; end if;
  if nullif(p ->> 'FILER', '') is null then raise exception 'Choose the test filer.'; end if;
  delete from public.complaint_test_route where true;
  for k, v in select key, value from jsonb_each_text(p) loop
    if k in ('FILER', 'L1', 'L2', 'L3', 'L4', 'FACTORY', 'ACCOUNTS') and nullif(v, '') is not null then
      insert into public.complaint_test_route (role, profile_id)
      select k, pr.id from public.profiles pr where pr.id = v::uuid and pr.status = 'ACTIVE';
      if not found then raise exception 'The person chosen for % is not an active user.', k; end if;
    end if;
  end loop;
end;
$$;
revoke all on function public.complaint_test_route_save(jsonb) from public, anon;
grant execute on function public.complaint_test_route_save(jsonb) to authenticated;

create or replace function public.complaint_test_route_clear()
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.complaint_test_is_superadmin() then raise exception 'Only the Super Admin can change this.'; end if;
  delete from public.complaint_test_route where true;
end;
$$;
revoke all on function public.complaint_test_route_clear() from public, anon;
grant execute on function public.complaint_test_route_clear() to authenticated;

-- For the mail code. stage: FILED (the filer is told), COORDINATOR, MANAGER or LEVEL (with
-- p_level), FACTORY, ACCOUNTS. Returns null for a normal complaint. For a test complaint it
-- returns the emails that may be mailed, which can be an empty list: send nothing then.
create or replace function public.complaint_test_mail_to(p_complaint uuid, p_stage text, p_level integer default null)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  c public.complaints%rowtype;
  want text;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found then return null; end if;
  if not exists (select 1 from public.complaint_test_route t where t.role = 'FILER' and t.profile_id = c.filed_by) then
    return null;
  end if;
  want := case upper(p_stage)
    when 'FILED' then 'FILER'
    when 'COORDINATOR' then 'FILER'
    when 'MANAGER' then 'L' || coalesce(p_level, 1)::text
    when 'LEVEL' then 'L' || coalesce(p_level, 2)::text
    when 'FACTORY' then 'FACTORY'
    when 'ACCOUNTS' then 'ACCOUNTS'
    else null end;
  return coalesce((
    select jsonb_agg(p.email)
    from public.complaint_test_route t join public.profiles p on p.id = t.profile_id
    where t.role = want and nullif(btrim(p.email), '') is not null
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.complaint_test_mail_to(uuid, text, integer) from public, anon, authenticated;
grant execute on function public.complaint_test_mail_to(uuid, text, integer) to service_role;

-- The routing function, with the test override at the top.
create or replace function public.complaint_manager_at(p_filer uuid, p_wanted integer, p_branch text default null)
returns table (approver_id uuid, approver_name text, manager_level integer)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  current_code text;
  next_code text;
  seen text[] := '{}';
  step integer := 0;
  found_id uuid;
  found_name text;
  found_level integer;
  person record;
  filer_branch text;
begin
  -- TEST ROUTING. When the filer is the test filer (table complaint_test_route), the level
  -- approvers are the people set on the Test Routing page, not the reporting line.
  -- A level with nobody set returns nobody, so a test complaint never reaches a real person.
  if exists (select 1 from public.complaint_test_route t where t.role = 'FILER' and t.profile_id = p_filer) then
    return query
      select pr.id, pr.name, p_wanted
      from public.complaint_test_route t
      join public.profiles pr on pr.id = t.profile_id
      where t.role = 'L' || p_wanted::text and pr.status = 'ACTIVE';
    return;
  end if;

  select upper(trim(p.employee_id)), sb.name into current_code, filer_branch
  from public.profiles p
  left join public.selling_branches sb on sb.id = p.selling_branch_id
  where p.id = p_filer;
  if current_code is null or current_code = '' then return; end if;

  while step < p_wanted loop
    select upper(trim(p.reporting_manager)) into next_code
    from public.profiles p
    where upper(trim(p.employee_id)) = current_code
    order by (p.status = 'ACTIVE') desc
    limit 1;
    exit when next_code is null or next_code = '' or next_code = any (seen) or next_code = current_code;
    seen := seen || next_code;

    select p.id, p.name, public.complaint_manager_in_branch(p.id, filer_branch) as in_branch into person
    from public.profiles p
    where upper(trim(p.employee_id)) = next_code and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
    order by p.created_at
    limit 1;

    -- (p_branch, the invoice's branch, is no longer used.)
    -- Level 1 (step = 0) is the direct manager and is never passed over.
    -- Above that, a manager from another branch is passed over and is not a level.
    if found and not person.in_branch and step >= 1 then
      current_code := next_code;
      continue;
    end if;

    step := step + 1;
    if found then
      found_id := person.id;
      found_name := person.name;
      found_level := step;
    end if;
    current_code := next_code;
  end loop;

  if found_id is null then return; end if;
  return query select found_id, found_name, found_level;
end;
$$;
revoke all on function public.complaint_manager_at(uuid, integer, text) from public, anon, authenticated;

notify pgrst, 'reload schema';
