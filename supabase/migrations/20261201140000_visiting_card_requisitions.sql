-- Visiting Card requisitions.
--
-- Flow:
--   1. Any employee raises a requisition (name, location, branch, designation,
--      official mobile, email; the date is today and is set by the database).
--   2. It goes to the employee's direct reporting manager (profiles.reporting_manager,
--      an employee code) to approve or reject.            PENDING_MANAGER
--   3. After approval it goes to the Visiting Card admin. Who is an admin is
--      decided by the Super Admin by hand (visiting_card_admins). PENDING_ADMIN
--   4. The admin marks it Completed (card ordered) or Rejected.   COMPLETED / REJECTED
--
-- No Edge Function is needed: every read and write is a security definer RPC,
-- and the tables have no direct policy, so the browser cannot touch them.

create sequence if not exists public.visiting_card_req_seq;

create table if not exists public.visiting_card_requisitions (
  id uuid primary key default gen_random_uuid(),
  req_no text not null unique,
  requester_id uuid not null references public.profiles (id) on delete cascade,
  requester_employee_id text,
  name text not null check (length(btrim(name)) > 0),
  location text not null check (length(btrim(location)) > 0),
  branch text not null check (length(btrim(branch)) > 0),
  designation text not null check (length(btrim(designation)) > 0),
  mobile text not null,
  email text not null,
  requisition_date date not null default ((now() at time zone 'Asia/Kolkata')::date),
  status text not null default 'PENDING_MANAGER'
    check (status in ('PENDING_MANAGER', 'PENDING_ADMIN', 'COMPLETED', 'REJECTED')),
  manager_id uuid references public.profiles (id) on delete set null,
  manager_name text,
  manager_decision text check (manager_decision in ('APPROVED', 'REJECTED')),
  manager_remarks text,
  manager_decided_at timestamptz,
  admin_id uuid references public.profiles (id) on delete set null,
  admin_name text,
  admin_decision text check (admin_decision in ('COMPLETED', 'REJECTED')),
  admin_remarks text,
  admin_decided_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_vcr_requester on public.visiting_card_requisitions (requester_id, created_at desc);
create index if not exists idx_vcr_manager on public.visiting_card_requisitions (manager_id, status);
create index if not exists idx_vcr_status on public.visiting_card_requisitions (status, created_at desc);

drop trigger if exists vcr_set_updated_at on public.visiting_card_requisitions;
create trigger vcr_set_updated_at
  before update on public.visiting_card_requisitions
  for each row execute function public.set_updated_at();

create table if not exists public.visiting_card_admins (
  profile_id uuid primary key references public.profiles (id) on delete cascade,
  added_by uuid references public.profiles (id) on delete set null,
  added_at timestamptz not null default now()
);

alter table public.visiting_card_requisitions enable row level security;
alter table public.visiting_card_admins enable row level security;
-- No policies on purpose: only the functions below read or write these tables.

-- ── helpers ─────────────────────────────────────────────────────────
create or replace function public.vc_is_superadmin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE')
$$;

-- A Super Admin is always an admin for this module.
create or replace function public.vc_is_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.vc_is_superadmin()
      or exists (
        select 1 from public.visiting_card_admins a
        join public.profiles p on p.id = a.profile_id
        where a.profile_id = auth.uid() and p.status = 'ACTIVE'
      )
$$;
revoke all on function public.vc_is_superadmin() from public, anon;
revoke all on function public.vc_is_admin() from public, anon;
grant execute on function public.vc_is_superadmin() to authenticated;
grant execute on function public.vc_is_admin() to authenticated;

-- ── the form's starting values ──────────────────────────────────────
create or replace function public.vc_profile()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  me record;
  mgr record;
begin
  select p.id, p.name, p.email, p.mobile_number, p.designation, p.employee_id, p.reporting_manager,
         coalesce(nullif(btrim(sb.name), ''), nullif(btrim(p.hr_branch), '')) as branch
  into me
  from public.profiles p
  left join public.selling_branches sb on sb.id = p.selling_branch_id
  where p.id = auth.uid();
  if not found then raise exception 'No profile found.'; end if;

  select m.id, m.name, m.employee_id into mgr
  from public.profiles m
  where nullif(btrim(me.reporting_manager), '') is not null
    and upper(btrim(m.employee_id)) = upper(btrim(me.reporting_manager))
    and m.status = 'ACTIVE' and m.role in ('ADMIN', 'SUPERADMIN')
  order by m.created_at
  limit 1;

  return jsonb_build_object(
    'name', me.name, 'email', me.email, 'mobile', me.mobile_number,
    'designation', me.designation, 'branch', me.branch, 'employeeId', me.employee_id,
    'managerName', mgr.name, 'managerEmployeeId', mgr.employee_id
  );
end;
$$;
revoke all on function public.vc_profile() from public, anon;
grant execute on function public.vc_profile() to authenticated;

-- ── what the signed-in person may see (drives the sidebar) ──────────
create or replace function public.vc_access()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
begin
  return jsonb_build_object(
    'isAdmin', public.vc_is_admin(),
    'isSuperAdmin', public.vc_is_superadmin(),
    'managerPending', (select count(*) from public.visiting_card_requisitions r where r.manager_id = auth.uid() and r.status = 'PENDING_MANAGER'),
    'hasManagerHistory', exists (select 1 from public.visiting_card_requisitions r where r.manager_id = auth.uid()),
    'adminPending', case when public.vc_is_admin()
      then (select count(*) from public.visiting_card_requisitions r where r.status = 'PENDING_ADMIN') else 0 end
  );
end;
$$;
revoke all on function public.vc_access() from public, anon;
grant execute on function public.vc_access() to authenticated;

-- ── raise a requisition ─────────────────────────────────────────────
create or replace function public.vc_submit(p jsonb)
returns text
language plpgsql security definer set search_path = public
as $$
declare
  me record;
  mgr record;
  v_name text := btrim(coalesce(p->>'name', ''));
  v_location text := btrim(coalesce(p->>'location', ''));
  v_branch text := btrim(coalesce(p->>'branch', ''));
  v_designation text := btrim(coalesce(p->>'designation', ''));
  v_mobile text := regexp_replace(coalesce(p->>'mobile', ''), '[\s-]', '', 'g');
  v_email text := lower(btrim(coalesce(p->>'email', '')));
  v_no text;
begin
  if v_name = '' or v_location = '' or v_branch = '' or v_designation = '' then
    raise exception 'Fill in name, location, branch and designation.';
  end if;
  if v_mobile !~ '^(\+91)?[6-9][0-9]{9}$' then
    raise exception 'Enter a valid 10 digit official mobile number.';
  end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Enter a valid email id.';
  end if;

  select p2.id, p2.employee_id, p2.reporting_manager into me
  from public.profiles p2 where p2.id = auth.uid() and p2.status = 'ACTIVE';
  if not found then raise exception 'Your account is not active.'; end if;
  -- Only a person given the Visiting Card feature (or the Super Admin) may raise one.
  if not (public.vc_is_superadmin() or exists (
    select 1 from public.profiles p3 where p3.id = auth.uid() and p3.permissions ? 'visitingCard'
  )) then
    raise exception 'You have not been given access to Visiting Card.';
  end if;

  select m.id, m.name into mgr
  from public.profiles m
  where nullif(btrim(me.reporting_manager), '') is not null
    and upper(btrim(m.employee_id)) = upper(btrim(me.reporting_manager))
    and m.status = 'ACTIVE' and m.role in ('ADMIN', 'SUPERADMIN')
  order by m.created_at
  limit 1;
  if mgr.id is null then
    raise exception 'No active reporting manager is on record for you. Ask the admin to update it, then try again.';
  end if;

  v_no := 'VC-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMM') || '-' || lpad(nextval('public.visiting_card_req_seq')::text, 4, '0');

  insert into public.visiting_card_requisitions (
    req_no, requester_id, requester_employee_id, name, location, branch, designation, mobile, email,
    manager_id, manager_name
  ) values (
    v_no, auth.uid(), me.employee_id, v_name, v_location, v_branch, v_designation, v_mobile, v_email,
    mgr.id, mgr.name
  );
  return v_no;
end;
$$;
revoke all on function public.vc_submit(jsonb) from public, anon;
grant execute on function public.vc_submit(jsonb) to authenticated;

-- ── lists ───────────────────────────────────────────────────────────
create or replace function public.vc_my_requisitions()
returns setof public.visiting_card_requisitions
language sql stable security definer set search_path = public
as $$
  select * from public.visiting_card_requisitions where requester_id = auth.uid() order by created_at desc
$$;
revoke all on function public.vc_my_requisitions() from public, anon;
grant execute on function public.vc_my_requisitions() to authenticated;

-- Waiting on the signed-in manager.
create or replace function public.vc_manager_inbox()
returns setof public.visiting_card_requisitions
language sql stable security definer set search_path = public
as $$
  select * from public.visiting_card_requisitions
  where manager_id = auth.uid() and status = 'PENDING_MANAGER' order by created_at
$$;
revoke all on function public.vc_manager_inbox() from public, anon;
grant execute on function public.vc_manager_inbox() to authenticated;

-- Everything the signed-in manager has decided.
create or replace function public.vc_manager_history()
returns setof public.visiting_card_requisitions
language sql stable security definer set search_path = public
as $$
  select * from public.visiting_card_requisitions
  where manager_id = auth.uid() and manager_decision is not null order by manager_decided_at desc
$$;
revoke all on function public.vc_manager_history() from public, anon;
grant execute on function public.vc_manager_history() to authenticated;

-- Admin Desk. The Super Admin sees every requisition. An assigned admin sees
-- only what is waiting for the admin stage and what that admin decided.
create or replace function public.vc_admin_list(p_all boolean default false)
returns setof public.visiting_card_requisitions
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.vc_is_admin() then raise exception 'Only a Visiting Card admin can open this.'; end if;
  return query
    select * from public.visiting_card_requisitions r
    where public.vc_is_superadmin()
       or r.status = 'PENDING_ADMIN'
       or r.admin_id = auth.uid()
    order by (r.status = 'PENDING_ADMIN') desc, r.created_at desc;
end;
$$;
revoke all on function public.vc_admin_list(boolean) from public, anon;
grant execute on function public.vc_admin_list(boolean) to authenticated;

-- ── decisions ───────────────────────────────────────────────────────
create or replace function public.vc_decide_manager(p_id uuid, p_approve boolean, p_remarks text default null)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  r public.visiting_card_requisitions;
begin
  if not p_approve and length(btrim(coalesce(p_remarks, ''))) = 0 then
    raise exception 'Give a reason when you reject.';
  end if;
  select * into r from public.visiting_card_requisitions where id = p_id for update;
  if not found or r.manager_id is distinct from auth.uid() then
    raise exception 'This requisition is not assigned to you.';
  end if;
  if r.status <> 'PENDING_MANAGER' then
    raise exception 'This requisition is already decided.';
  end if;
  update public.visiting_card_requisitions
  set manager_decision = case when p_approve then 'APPROVED' else 'REJECTED' end,
      manager_remarks = nullif(btrim(coalesce(p_remarks, '')), ''),
      manager_decided_at = now(),
      status = case when p_approve then 'PENDING_ADMIN' else 'REJECTED' end
  where id = p_id;
end;
$$;
revoke all on function public.vc_decide_manager(uuid, boolean, text) from public, anon;
grant execute on function public.vc_decide_manager(uuid, boolean, text) to authenticated;

create or replace function public.vc_decide_admin(p_id uuid, p_complete boolean, p_remarks text default null)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  r public.visiting_card_requisitions;
  me_name text;
begin
  if not public.vc_is_admin() then raise exception 'Only a Visiting Card admin can decide this.'; end if;
  if not p_complete and length(btrim(coalesce(p_remarks, ''))) = 0 then
    raise exception 'Give a reason when you reject.';
  end if;
  select * into r from public.visiting_card_requisitions where id = p_id for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if r.status <> 'PENDING_ADMIN' then raise exception 'This requisition is not waiting for the admin.'; end if;
  select name into me_name from public.profiles where id = auth.uid();
  update public.visiting_card_requisitions
  set admin_id = auth.uid(), admin_name = me_name,
      admin_decision = case when p_complete then 'COMPLETED' else 'REJECTED' end,
      admin_remarks = nullif(btrim(coalesce(p_remarks, '')), ''),
      admin_decided_at = now(),
      status = case when p_complete then 'COMPLETED' else 'REJECTED' end
  where id = p_id;
end;
$$;
revoke all on function public.vc_decide_admin(uuid, boolean, text) from public, anon;
grant execute on function public.vc_decide_admin(uuid, boolean, text) to authenticated;

-- Removes the first version of the admin assignment, which nothing uses now.
drop function if exists public.vc_admin_roster();
drop function if exists public.vc_set_admins(uuid[]);

-- ── Super Admin: who the admins are ─────────────────────────────────
-- Set from Users > Employees > Edit features (a "Visiting Card admin" box).
create or replace function public.vc_admin_ids()
returns uuid[]
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.vc_is_superadmin() then raise exception 'Only the Super Admin can open this.'; end if;
  return coalesce((select array_agg(profile_id) from public.visiting_card_admins), '{}');
end;
$$;
revoke all on function public.vc_admin_ids() from public, anon;
grant execute on function public.vc_admin_ids() to authenticated;

create or replace function public.vc_set_admin(p_profile_id uuid, p_admin boolean)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.vc_is_superadmin() then raise exception 'Only the Super Admin can change this.'; end if;
  if p_admin then
    insert into public.visiting_card_admins (profile_id, added_by)
    select p.id, auth.uid() from public.profiles p where p.id = p_profile_id and p.status = 'ACTIVE'
    on conflict (profile_id) do nothing;
  else
    delete from public.visiting_card_admins where profile_id = p_profile_id;
  end if;
end;
$$;
revoke all on function public.vc_set_admin(uuid, boolean) from public, anon;
grant execute on function public.vc_set_admin(uuid, boolean) to authenticated;

-- Make the new functions visible to the API straight away.
notify pgrst, 'reload schema';
