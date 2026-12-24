-- Complaint routing, step 1: the L3 / L4 approver lists and a per-employee route table.
-- Nothing in the app or the current complaint flow uses these yet.
--
-- Flow (to be built later):
--   0 to 25,000       : Coordinator > L1 > L2 > Accounts
--   25,001 to 50,000  : Coordinator > L1 > L3 > Accounts
--   above 50,000      : Coordinator > L1 > Factory > L4 > Accounts
-- L1 = filer's reporting manager. L2 = L1's reporting manager.
-- If L2 is an L3 or L4 person, L2 is skipped and L1 approves as L2 as well.
-- L3 can hold more than one person. L3 / L4 are set from the UI later.

begin;

-- 1. L3 / L4 approvers
create table if not exists public.complaint_route_level_member (
  level text not null check (level in ('L3', 'L4')),
  profile_id uuid not null references public.profiles(id) on delete cascade,
  is_active boolean not null default true,
  added_at timestamptz not null default now(),
  primary key (level, profile_id)
);

alter table public.complaint_route_level_member enable row level security;

drop policy if exists "complaint_route_level_member_select" on public.complaint_route_level_member;
create policy "complaint_route_level_member_select"
  on public.complaint_route_level_member for select to authenticated using (true);

drop policy if exists "complaint_route_level_member_superadmin_write" on public.complaint_route_level_member;
create policy "complaint_route_level_member_superadmin_write"
  on public.complaint_route_level_member for all to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE'))
  with check (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE'));

grant select, insert, update, delete on public.complaint_route_level_member to authenticated;

insert into public.complaint_route_level_member (level, profile_id)
select v.level, p.id
from (values ('L3', 'D02313'), ('L3', 'D10492'), ('L4', 'S01512')) as v(level, code)
join lateral (
  select x.id from public.profiles x
  where upper(btrim(x.employee_id)) = v.code
  order by (x.status = 'ACTIVE') desc, x.created_at
  limit 1
) p on true
on conflict (level, profile_id) do nothing;

-- 2. Route table, one row per employee (active and inactive). It is a view, so it
--    always reads the current profiles and member lists.
drop view if exists public.complaint_route_matrix;
create view public.complaint_route_matrix as
with emp as (
  select distinct on (upper(btrim(p.employee_id)))
         upper(btrim(p.employee_id)) as code, p.name, p.selling_branch_id,
         upper(nullif(btrim(p.reporting_manager), '')) as mgr, p.status
  from public.profiles p
  where nullif(btrim(p.employee_id), '') is not null and p.role in ('ADMIN', 'SUPERADMIN')
  order by upper(btrim(p.employee_id)), (p.status = 'ACTIVE') desc, p.created_at
),
lvl as (
  select m.level, upper(btrim(p.employee_id)) as code, p.name
  from public.complaint_route_level_member m
  join public.profiles p on p.id = m.profile_id
  where m.is_active
),
lvl_txt as (
  select level, string_agg(name || ' (' || code || ')', ', ' order by name) as txt from lvl group by level
),
coord as (
  select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name) as txt
  from public.complaint_coordinator_member c join public.profiles p on p.id = c.profile_id
),
fac as (
  select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name) as txt
  from public.complaint_factory_member f join public.profiles p on p.id = f.profile_id
),
acc as (
  select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name) as txt
  from public.complaint_accounts_member a join public.profiles p on p.id = a.profile_id
),
base as (
  -- Branch: the profile's branch if set, else the HR user table's branch matched to a
  -- selling branch code by name. Four HR names are spelled differently and are mapped
  -- here. An HR name with no clear code (UTTAR PRADESH, KARNATAKA) is shown as it is.
  select e.*,
         coalesce(sb.code, hsb.code, nullif(btrim(h.branch), '')) as branch_code,
         m1.code as m1_code, m1.name || ' (' || m1.code || ')' || case when m1.status <> 'ACTIVE' then ' [INACTIVE]' else '' end as m1_txt,
         m2.code as m2_code, m2.name || ' (' || m2.code || ')' || case when m2.status <> 'ACTIVE' then ' [INACTIVE]' else '' end as m2_txt,
         exists (select 1 from lvl where lvl.code = m2.code) as m2_is_level
  from emp e
  left join public.selling_branches sb on sb.id = e.selling_branch_id
  left join public.hr_users h on upper(btrim(h.employee_id)) = e.code
  left join public.selling_branches hsb on upper(btrim(hsb.name)) =
       case upper(btrim(h.branch))
         when 'HP- TRICITY'  then 'HP-TRICITY'
         when 'ORISSA'       then 'ODISHA'
         when 'KOLKATA(H.O)' then 'KOLKATA CORPORATE OFFICE'
         when 'WESTERN U.P'  then 'WEST U.P.'
         else upper(btrim(h.branch))
       end
  left join emp m1 on m1.code = e.mgr and m1.code <> e.code
  left join emp m2 on m2.code = m1.mgr and m2.code not in (e.code, m1.code)
)
select
  b.name as emp_name,
  b.code as emp_id,
  b.branch_code as branch_id,
  case when b.status = 'ACTIVE' then 'Active' else 'Inactive' end as status,
  (select txt from coord) as coordinator,
  b.m1_txt as l1,
  case when b.m2_is_level then b.m1_txt else b.m2_txt end as l2,
  case when b.m2_is_level then 'L1 acts as L2' end as l2_note,
  (select txt from lvl_txt where level = 'L3') as l3,
  (select txt from fac) as factory,
  (select txt from lvl_txt where level = 'L4') as l4,
  (select txt from acc) as accounts,
  'Coordinator > L1' || case when b.m2_is_level then ' (also L2)' else ' > L2' end || ' > Accounts' as route_0_to_25000,
  'Coordinator > L1 > L3 > Accounts' as route_25001_to_50000,
  'Coordinator > L1 > Factory > L4 > Accounts' as route_above_50000
from base b
;

revoke all on public.complaint_route_matrix from public, anon, authenticated;

commit;

notify pgrst, 'reload schema';

-- Check
select level, p.employee_id, p.name, m.is_active
from public.complaint_route_level_member m join public.profiles p on p.id = m.profile_id
order by level, p.name;

select * from public.complaint_route_matrix order by status, emp_name;
