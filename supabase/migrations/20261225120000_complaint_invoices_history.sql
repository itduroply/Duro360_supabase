-- Complaint invoice dropdown: show invoices from 2024-25 and 2025-26 too, not only the open year.
-- Open year comes from dealer_sales (line level). Closed years come from dealer_sales_history,
-- which holds document totals only, so manufacturing_factory and billing_branch are null for them.
-- A document found in dealer_sales is not repeated from history.

create or replace function public.complaint_invoices(p_dealer_code text)
returns table(document_number text, document_date date, net_amount numeric, manufacturing_factory text, billing_branch text)
language plpgsql
stable security definer
set search_path to 'public'
as $function$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  return query
  with cur as (
    select s.document_number,
           max(s.document_date) as document_date,
           sum(s.net_amount) as net_amount,
           string_agg(distinct nullif(trim(s.source_name), ''), ', ') as manufacturing_factory,
           string_agg(distinct nullif(trim(s.billing_branch_name), ''), ', ') as billing_branch
    from public.dealer_sales s
    where s.customer_code = p_dealer_code
      and s.document_number is not null
    group by s.document_number
  ),
  hist as (
    select h.document_number,
           max(h.document_date) as document_date,
           sum(h.net_amount) as net_amount,
           null::text as manufacturing_factory,
           null::text as billing_branch
    from public.dealer_sales_history h
    where h.customer_code = p_dealer_code
      and h.document_number is not null
      and h.document_date >= date '2024-04-01'
      and not exists (select 1 from cur c where c.document_number = h.document_number)
    group by h.document_number
  )
  select a.document_number, a.document_date, a.net_amount, a.manufacturing_factory, a.billing_branch
  from (select * from cur union all select * from hist) a
  where a.net_amount > 0
  order by a.document_date desc nulls last, a.document_number desc
  limit 1000;
end;
$function$;

-- Check: CS0146 should now list 2 + 15 = 17 invoices.
-- select count(*), min(document_date), max(document_date) from public.complaint_invoices('CS0146');
