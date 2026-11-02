-- The dealer's details for one saved complaint, so the approval page and the edit
-- page can show the same dealer information as the filing form.
-- Anyone who may read the complaint may read these details.
-- Credit limit is left out on purpose.
--
-- Needs 20261128130000_complaint_coordinator_edit.sql applied first
-- (it defines can_see_complaint).

create or replace function public.complaint_dealer_details(p_complaint uuid)
returns table (
  customer_code text, customer_name text, zone text, selling_branch text,
  mobile_no text, email text,
  market_name text, city text, state text, customer_group text, salesman text
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found
     or not public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status) then
    raise exception 'You do not have access to this complaint.';
  end if;

  return query
  select c.dealer_code,
         coalesce(max(s.customer_name), max(d.customer_name), c.dealer_name, c.dealer_code),
         max(s.zone),
         c.selling_branch,
         nullif(trim(max(d.mobile_no)), ''),
         nullif(trim(max(d.email)), ''),
         nullif(trim(coalesce(max(d.market_name), max(s.market_name))), ''),
         nullif(trim(max(s.city)), ''),
         nullif(trim(max(s.state)), ''),
         nullif(trim(max(s.customer_group)), ''),
         nullif(trim(max(s.agent_salesman_name)), '')
  from (select 1) one
  left join public.dealer_sales s on s.customer_code = c.dealer_code
  left join public.dealer_directory d on d.customer_code = c.dealer_code;
end;
$$;

revoke all on function public.complaint_dealer_details(uuid) from public;
grant execute on function public.complaint_dealer_details(uuid) to authenticated;
