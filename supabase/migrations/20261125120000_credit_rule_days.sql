-- Dealer Unlocking: a Temporary routing rule can also test the dealer's Assigned days.
--
-- A rule keeps its amount test (condition_operator, amount_min, amount_max). It
-- may add a days test (days_operator, days_min, days_max) on the Assigned days
-- of the dealer. amount_days_join says how the two tests combine:
--   AND  both tests must pass
--   OR   either test passing is enough
-- A rule with no days test (days_operator is null) works as before, so every
-- rule saved earlier keeps its meaning.

alter table public.requester_approval_rule
  add column if not exists days_operator text,
  add column if not exists days_min integer,
  add column if not exists days_max integer,
  add column if not exists amount_days_join text not null default 'AND';

alter table public.requester_approval_rule drop constraint if exists requester_approval_rule_days_operator_check;
alter table public.requester_approval_rule
  add constraint requester_approval_rule_days_operator_check
  check (days_operator is null or days_operator in ('<', '<=', '>', '>=', 'between'));

alter table public.requester_approval_rule drop constraint if exists requester_approval_rule_amount_days_join_check;
alter table public.requester_approval_rule
  add constraint requester_approval_rule_amount_days_join_check
  check (amount_days_join in ('AND', 'OR'));

alter table public.requester_approval_rule drop constraint if exists requester_approval_rule_days_shape_check;
alter table public.requester_approval_rule
  add constraint requester_approval_rule_days_shape_check
  check (
    (days_operator is null and days_min is null and days_max is null)
    or (days_operator = 'between' and days_min >= 0 and days_max is not null and days_max >= days_min)
    or (days_operator in ('<', '<=', '>', '>=') and days_min >= 0 and days_max is null)
  );
