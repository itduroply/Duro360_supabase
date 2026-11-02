-- Four money figures for the Super Admin dashboard cards, all dealers
-- together, in rupees:
--   outstanding_total   open items now (credits not yet set off count as minus)
--   outstanding_over_90 open items whose document date is more than 90 days
--                       old, the same ageing the credit approval form uses
--   sales_fy            basic amount invoiced since 1 April of this financial year
--   receipts_month      receipts with a voucher date in this calendar month
-- Months and the financial year follow Indian time.
--
-- Called only by the manage-users Edge Function (service role), which checks
-- that the caller is a Super Admin. Nobody else can run it.
create or replace function public.dealer_money_summary()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with today as (
    select (now() at time zone 'Asia/Kolkata')::date as d
  ),
  bounds as (
    select
      d,
      date_trunc('month', d)::date as month_start,
      (case when extract(month from d) >= 4
            then make_date(extract(year from d)::int, 4, 1)
            else make_date(extract(year from d)::int - 1, 4, 1) end) as fy_start
    from today
  )
  select jsonb_build_object(
    'outstandingTotal',
      coalesce((select sum(balance_due) from dealer_outstanding), 0),
    'outstandingOver90',
      coalesce((select sum(o.balance_due) from dealer_outstanding o, bounds b
                where o.document_date is null or o.document_date < b.d - 90), 0),
    'salesFy',
      coalesce((select sum(s.basic_amount) from dealer_sales s, bounds b
                where s.document_date >= b.fy_start), 0),
    'receiptsMonth',
      coalesce((select sum(r.net_amount) from dealer_receipts r, bounds b
                where r.voucher_date >= b.month_start
                  and r.voucher_date < (b.month_start + interval '1 month')), 0),
    'financialYearStart', (select extract(year from fy_start)::int from bounds),
    'month', (select to_char(month_start, 'Mon YYYY') from bounds)
  )
$$;

revoke all on function public.dealer_money_summary() from public, anon, authenticated;
grant execute on function public.dealer_money_summary() to service_role;
