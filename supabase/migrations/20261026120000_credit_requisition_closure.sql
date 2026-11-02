-- Dealer Unlocking: EDP closes an approved request.
--
-- After the last Approver approves, the request comes to EDP. EDP does the
-- work on it and then closes it. The closure is its own record, so the
-- requisition status keeps its current values (pending, referred, approved,
-- rejected) and every function that reads it is unchanged.
--
-- A request is closed when it has a row here. Only an approved request can be
-- closed, and only once. That is checked in credit-close-requisition.

create table if not exists public.requisition_closure (
  requisition_id uuid primary key references public.requisition (requisition_id) on delete cascade,
  closed_by_employee_id bigint not null references public.employee_profile (employee_id),
  remark text not null,
  closed_at timestamptz not null default now()
);

create index if not exists requisition_closure_by_idx
  on public.requisition_closure (closed_by_employee_id, closed_at desc);

-- Same as the other credit tables: only the credit-* functions (service role)
-- read and write it.
alter table public.requisition_closure enable row level security;
