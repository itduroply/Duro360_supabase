-- Invoice lookup for the complaint form now also returns the billing branch.
-- Needs 20261124120000_complaint_register_details.sql applied first.

drop function if exists public.complaint_invoices(text);
create function public.complaint_invoices(p_dealer_code text)
returns table (document_number text, document_date date, net_amount numeric, manufacturing_factory text, billing_branch text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  return query
  select s.document_number,
         max(s.document_date),
         sum(s.net_amount),
         string_agg(distinct nullif(trim(s.source_name), ''), ', '),
         string_agg(distinct nullif(trim(s.billing_branch_name), ''), ', ')
  from public.dealer_sales s
  where s.customer_code = p_dealer_code
    and s.document_number is not null
  group by s.document_number
  having sum(s.net_amount) > 0
  order by max(s.document_date) desc nulls last, s.document_number desc
  limit 300;
end;
$$;

revoke all on function public.complaint_invoices(text) from public;
grant execute on function public.complaint_invoices(text) to authenticated;
