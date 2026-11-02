-- Every address of a dealer, read-only, for the complaint screens.
-- Source: public.dealer_addresses (20261202120000, filled by scripts/importDealerAddresses.js).
--
--  complaint_dealer_addresses(dealer code)  : filing form. Same rule as the other
--                                             filing lookups (can_manage_complaints).
--  complaint_dealer_addresses_for(complaint): edit page, approval page, PDF.
--                                             Anyone who may read the complaint may read these.
--
-- Needs 20261202120000_add_dealer_addresses.sql and 20261128130000_complaint_coordinator_edit.sql first.

create or replace function public.complaint_dealer_addresses(p_dealer_code text)
returns table (source_id text, raw jsonb)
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
  select a.source_id, a.raw
  from public.dealer_addresses a
  where a.customer_code = p_dealer_code
  order by a.source_id;
end;
$$;

create or replace function public.complaint_dealer_addresses_for(p_complaint uuid)
returns table (source_id text, raw jsonb)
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
  select a.source_id, a.raw
  from public.dealer_addresses a
  where a.customer_code = c.dealer_code
  order by a.source_id;
end;
$$;

revoke all on function public.complaint_dealer_addresses(text) from public;
revoke all on function public.complaint_dealer_addresses_for(uuid) from public;
grant execute on function public.complaint_dealer_addresses(text) to authenticated;
grant execute on function public.complaint_dealer_addresses_for(uuid) to authenticated;
