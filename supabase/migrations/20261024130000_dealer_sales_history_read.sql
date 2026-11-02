-- Let a signed-in Dealer read their own rows of dealer_sales_history (closed
-- financial years), so the Invoices page can show last year and the year
-- before. Same rule as dealer_sales: a Dealer sees only their own customer_code.

create policy "dealer_sales_history_select_own"
  on public.dealer_sales_history for select
  to authenticated
  using (customer_code = public.current_dealer_code());

grant select on public.dealer_sales_history to authenticated;
