-- dealer_sales held two copies of the same sales line (e.g. Ventura: 10237 rows
-- against 9694 in Launcher; basic amount 250494345.886 against 237569482.137).
--
-- Cause: Launcher's daily reload gives every sales line a new id. sync_sales()
-- pass 1 adds the new ids, but the old ids stay until reconcile_sales() runs at
-- 21:00 UTC. In between, each line exists twice and every sum is too high.
--
-- A line is identified by (document_type, document_number, row_no). Launcher has
-- one row per key; keeping only the highest src_id per key gives the Launcher
-- counts and sums (checked for Ventura: 9694 rows, 237569482.137).
--
-- 1. Remove the stale copies that exist now.
-- 2. A statement trigger removes the older copy as soon as a newer one is
--    inserted, so the table matches Launcher after every sync run.
-- Rows with a null key part are left alone.

delete from public.dealer_sales o
using public.dealer_sales n
where o.document_type = n.document_type
  and o.document_number = n.document_number
  and o.row_no = n.row_no
  and o.src_id < n.src_id;

create or replace function public.dealer_sales_drop_stale_copies()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  delete from public.dealer_sales o
  using new_rows n
  where o.document_type = n.document_type
    and o.document_number = n.document_number
    and o.row_no = n.row_no
    and o.src_id < n.src_id;
  return null;
end;
$$;
revoke all on function public.dealer_sales_drop_stale_copies() from public, anon, authenticated;

drop trigger if exists dealer_sales_drop_stale_copies on public.dealer_sales;
create trigger dealer_sales_drop_stale_copies
  after insert on public.dealer_sales
  referencing new table as new_rows
  for each statement
  execute function public.dealer_sales_drop_stale_copies();
