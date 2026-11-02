-- Dealer Unlocking: a Temporary routing rule can name a second approver.
--
-- A rule keeps its first approver (approver_employee_id, always set) and may
-- name one more here. When a request matches the rule, both approvers are told
-- and either one can decide it. Whoever acts first decides; the request then
-- leaves the other approver's list.
--
-- At submit the two approvers are copied to requisition_approver at level 1,
-- the same table a Permanent request uses, so a later change to the rule does
-- not reach a request already sent.

alter table public.requester_approval_rule
  add column if not exists second_approver_employee_id bigint references public.employee_profile (employee_id);

alter table public.requester_approval_rule
  drop constraint if exists requester_approval_rule_second_approver_differs;
alter table public.requester_approval_rule
  add constraint requester_approval_rule_second_approver_differs
  check (second_approver_employee_id is null or second_approver_employee_id <> approver_employee_id);
