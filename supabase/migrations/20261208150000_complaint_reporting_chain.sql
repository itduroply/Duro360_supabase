-- Reporting chain for quality complaints, built from the HR user table (public.hr_users).
-- One row per person in hr_users (active and inactive): their details, then the reporting manager
-- up to 4 levels (l1 = direct manager, l2 = that manager's manager, ... l4), each with code, name
-- and status (active / inactive). chain_text reads: Kumari Gudiya (D10707) -> <l1> -> <l2> -> ...
-- Date of birth is not copied. DB only: nothing in the app uses this table.
-- Refresh after the HR data changes:  select public.refresh_complaint_reporting_chain();

drop table if exists public.complaint_reporting_chain;

create table public.complaint_reporting_chain (
  employee_id text primary key,
  full_name text,
  email text,
  phone text,
  role text,
  status text,
  is_active boolean not null default false,
  region text,
  branch text,
  sub_branch text,
  department text,
  sub_department text,
  grade text,
  designation text,
  date_of_joining date,
  leaving_date date,
  reporting_manager_code text,
  chain_text text,
  l1_code text, l1_name text, l1_status text,
  l2_code text, l2_name text, l2_status text,
  l3_code text, l3_name text, l3_status text,
  l4_code text, l4_name text, l4_status text,
  refreshed_at timestamptz not null default now()
);

create index complaint_reporting_chain_mgr_idx on public.complaint_reporting_chain (reporting_manager_code);

alter table public.complaint_reporting_chain enable row level security;
create policy "complaint_reporting_chain_select_superadmin"
  on public.complaint_reporting_chain for select
  to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE'));
grant select on public.complaint_reporting_chain to authenticated;

create or replace function public.refresh_complaint_reporting_chain()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  n integer;
begin
  delete from public.complaint_reporting_chain where true;

  insert into public.complaint_reporting_chain (
    employee_id, full_name, email, phone, role, status, is_active, region, branch, sub_branch,
    department, sub_department, grade, designation, date_of_joining, leaving_date,
    reporting_manager_code, chain_text,
    l1_code, l1_name, l1_status, l2_code, l2_name, l2_status, l3_code, l3_name, l3_status, l4_code, l4_name, l4_status, refreshed_at
  )
  with recursive u as (
    select upper(btrim(h.employee_id)) as code, upper(nullif(btrim(h.reporting_manager), '')) as mgr, h.*
    from public.hr_users h
  ),
  chain (start_code, lvl, mgr_code, path) as (
    select u.code, 1, u.mgr, array[u.code]
    from u where u.mgr is not null
    union all
    select c.start_code, c.lvl + 1, u.mgr, c.path || c.mgr_code
    from chain c
    join u on u.code = c.mgr_code
    where u.mgr is not null and not (u.mgr = any (c.path || c.mgr_code)) and c.lvl < 4
  ),
  steps as (
    select c.start_code, c.lvl, c.mgr_code, m.full_name as mgr_name, lower(btrim(m.status)) as mgr_status
    from chain c
    left join u m on m.code = c.mgr_code
  ),
  agg as (
    select s.start_code,
           string_agg(coalesce(s.mgr_name, '?') || ' (' || s.mgr_code || ')', ' -> ' order by s.lvl) as tail,
           max(s.mgr_code) filter (where s.lvl = 1) as l1_code, max(s.mgr_name) filter (where s.lvl = 1) as l1_name, max(s.mgr_status) filter (where s.lvl = 1) as l1_status,
           max(s.mgr_code) filter (where s.lvl = 2) as l2_code, max(s.mgr_name) filter (where s.lvl = 2) as l2_name, max(s.mgr_status) filter (where s.lvl = 2) as l2_status,
           max(s.mgr_code) filter (where s.lvl = 3) as l3_code, max(s.mgr_name) filter (where s.lvl = 3) as l3_name, max(s.mgr_status) filter (where s.lvl = 3) as l3_status,
           max(s.mgr_code) filter (where s.lvl = 4) as l4_code, max(s.mgr_name) filter (where s.lvl = 4) as l4_name, max(s.mgr_status) filter (where s.lvl = 4) as l4_status
    from steps s
    group by s.start_code
  )
  select u.code, u.full_name, u.email, u.phone, u.role, lower(btrim(u.status)), lower(btrim(u.status)) = 'active',
         u.region, u.branch, u.sub_branch, u.department, u.sub_department, u.grade, u.designation,
         u.date_of_joining, u.leaving_date,
         u.mgr,
         coalesce(u.full_name, '?') || ' (' || u.code || ')' || coalesce(' -> ' || a.tail, ''),
         a.l1_code, a.l1_name, a.l1_status, a.l2_code, a.l2_name, a.l2_status, a.l3_code, a.l3_name, a.l3_status, a.l4_code, a.l4_name, a.l4_status, now()
  from u
  left join agg a on a.start_code = u.code;

  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function public.refresh_complaint_reporting_chain() from public, anon, authenticated;

notify pgrst, 'reload schema';
