-- Dealer Unlocking: configurable approval levels for Permanent requests.
--
-- A Temporary request is routed by the amount rules, as before. A Permanent
-- request ignores amounts. It goes through the levels set here, in order:
-- Level 1, then Level 2, and so on. Each level has one or more approvers, and
-- any one of them can approve for that level. The last level's approval makes
-- the request Approved.
--
-- A Super Admin edits the levels on the Credit Users screen. A request keeps the
-- approvers it was sent with (requisition_approver), so a later change applies
-- only to requests sent after it.
--
-- Needs 20261023120000_credit_permanent_final_approval.sql first.

-- The current setup. Levels are 1, 2, 3 ... with no gaps. The functions check that.
create table if not exists public.credit_permanent_approver (
  id bigint generated always as identity primary key,
  level smallint not null check (level >= 1),
  approver_employee_id bigint not null references public.employee_profile (employee_id),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create unique index if not exists credit_permanent_approver_one_per_person
  on public.credit_permanent_approver (level, approver_employee_id)
  where is_active;

-- The approvers a Permanent request was sent with, copied when it is sent.
create table if not exists public.requisition_approver (
  requisition_id uuid not null references public.requisition (requisition_id) on delete cascade,
  level smallint not null check (level >= 1),
  approver_employee_id bigint not null references public.employee_profile (employee_id),
  primary key (requisition_id, level, approver_employee_id)
);

create index if not exists requisition_approver_by_person_idx
  on public.requisition_approver (approver_employee_id);

-- Same as the other credit tables: only the credit-* functions (service role)
-- read and write them.
alter table public.credit_permanent_approver enable row level security;
alter table public.requisition_approver enable row level security;

-- approval_stage is the level the request is at now. total_levels is how many
-- levels it was sent with. A Temporary request is always 1 of 1.
alter table public.requisition drop constraint if exists requisition_approval_stage_check;
alter table public.requisition add constraint requisition_approval_stage_check check (approval_stage >= 1);
alter table public.requisition add column if not exists total_levels smallint not null default 1;

-- One approval row per level, not one per request.
alter table public.requisition_first_approval add column if not exists level smallint not null default 1;
alter table public.requisition_first_approval drop constraint if exists requisition_first_approval_pkey;
alter table public.requisition_first_approval add primary key (requisition_id, level);

-- Requests sent under the earlier two-step design keep working: they become
-- 2-level requests with the people they already had.
update public.requisition
set total_levels = 2
where final_approver_employee_id is not null and total_levels = 1;

insert into public.requisition_approver (requisition_id, level, approver_employee_id)
select requisition_id, 2, final_approver_employee_id
from public.requisition
where final_approver_employee_id is not null
on conflict do nothing;

insert into public.requisition_approver (requisition_id, level, approver_employee_id)
select requisition_id, 1, assigned_to_employee_id
from public.requisition
where final_approver_employee_id is not null and approval_stage = 1
on conflict do nothing;

insert into public.requisition_approver (requisition_id, level, approver_employee_id)
select r.requisition_id, 1, f.approved_by_employee_id
from public.requisition r
join public.requisition_first_approval f on f.requisition_id = r.requisition_id
where r.final_approver_employee_id is not null and r.approval_stage = 2
on conflict do nothing;

-- requisition.final_approver_employee_id and employee_profile
-- .final_approver_employee_id are no longer read. They are left in place and
-- can be dropped once this is confirmed.
