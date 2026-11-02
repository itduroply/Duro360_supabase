-- Target close date and actual close date on a complaint.
--
-- target_close_date: the complaint date plus 30 days. The complaint should be
--   closed within 30 days of filing. It is worked out by the database, so it
--   always follows complaint_date and nobody types it in.
-- actual_close_date: the day the complaint closed. A complaint closes when it
--   is APPROVED (the last approver said yes), REJECTED (any approver said no)
--   or RESOLVED (older status). The date is the same either way. A trigger
--   sets it when the status changes, so every path that closes a complaint
--   (complaint_decide and any later one) is covered.
--
-- Needs 20261124120000_complaint_register_details.sql applied first (complaint_date).

alter table public.complaints
  add column if not exists target_close_date date generated always as (complaint_date + 30) stored,
  add column if not exists actual_close_date date;

create or replace function public.complaint_set_actual_close_date()
returns trigger
language plpgsql
as $$
begin
  if new.status in ('APPROVED', 'REJECTED', 'RESOLVED') then
    if new.actual_close_date is null then
      new.actual_close_date := (now() at time zone 'Asia/Kolkata')::date;
    end if;
  else
    -- Open again (for example a status put back by hand): no close date.
    new.actual_close_date := null;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_complaint_actual_close_date on public.complaints;
create trigger trg_complaint_actual_close_date
  before insert or update of status on public.complaints
  for each row execute function public.complaint_set_actual_close_date();

-- Complaints that closed before this change: use the day of the last decision.
update public.complaints c
set actual_close_date = (
  coalesce(
    c.approved_at,
    (select max(a.decided_at) from public.complaint_approval a where a.complaint_id = c.id),
    c.created_at
  ) at time zone 'Asia/Kolkata'
)::date
where c.status in ('APPROVED', 'REJECTED', 'RESOLVED')
  and c.actual_close_date is null;
