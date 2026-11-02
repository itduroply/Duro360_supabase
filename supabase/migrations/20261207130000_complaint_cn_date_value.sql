-- The accounts team now records the CN date and the CN value when it closes a complaint.
-- The complaint-approvals function saves them right after complaint_decide closes the complaint.
alter table public.complaints
  add column if not exists cn_date date,
  add column if not exists cn_value numeric;
