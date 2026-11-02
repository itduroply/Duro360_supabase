-- Dealer Unlocking: two-step approval for Permanent credit limit requests.
--
-- A Temporary request is decided by one Approver, as before. A Permanent
-- request goes to the Approver picked by the Requester's routing rules first
-- (stage 1). When that Approver approves, the request moves to the Requester's
-- Final Approver (stage 2). Only the Final Approver's approval makes it
-- Approved. A rejection or query at either stage works as it does today.
--
-- The credit tables were created outside this folder, so every change here is
-- an "add if missing". Apply this BEFORE deploying the credit-* functions that
-- read these columns.

-- The person who gives the final approval on this Requester's Permanent
-- requests. Set by a Super Admin under Credit Users. Empty for everyone else.
alter table public.employee_profile
  add column if not exists final_approver_employee_id bigint
    references public.employee_profile (employee_id);

alter table public.employee_profile
  drop constraint if exists employee_profile_final_approver_not_self;
alter table public.employee_profile
  add constraint employee_profile_final_approver_not_self
    check (final_approver_employee_id is null or final_approver_employee_id <> employee_id);

-- 1 = with the first Approver, 2 = with the Final Approver. Every existing
-- request stays at 1, which is the one-step behaviour they already had.
-- final_approver_employee_id is copied from the Requester when the request is
-- sent, so a later change to the Requester does not move a request in flight.
alter table public.requisition
  add column if not exists approval_stage smallint not null default 1,
  add column if not exists final_approver_employee_id bigint
    references public.employee_profile (employee_id);

alter table public.requisition
  drop constraint if exists requisition_approval_stage_check;
alter table public.requisition
  add constraint requisition_approval_stage_check check (approval_stage in (1, 2));

-- The stage 1 approval of a Permanent request. requisition_approval keeps
-- holding the final decision only, so everything that reads it today (history,
-- timeline, EDP list) is unchanged.
create table if not exists public.requisition_first_approval (
  requisition_id uuid primary key references public.requisition (requisition_id) on delete cascade,
  requester_employee_id bigint not null references public.employee_profile (employee_id),
  approved_by_employee_id bigint not null references public.employee_profile (employee_id),
  remark text not null,
  approved_at timestamptz not null default now()
);

create index if not exists requisition_first_approval_by_idx
  on public.requisition_first_approval (approved_by_employee_id, approved_at desc);

-- Same as the other credit tables: only the credit-* functions (service role)
-- read and write it.
alter table public.requisition_first_approval enable row level security;

-- Used by the Permanent form to find a dealer's earlier requests quickly.
create index if not exists requisition_form_dealer_idx
  on public.requisition ((form_data ->> 'dealerCode'), status);
