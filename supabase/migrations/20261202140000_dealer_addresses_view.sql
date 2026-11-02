-- A readable view of public.dealer_addresses: every source column of
-- customer_master_addresses as its own column, read from `raw`. A view stores
-- nothing, so it costs no disk (generated columns rewrote the whole table once
-- per column and filled the database disk). Dates stay text.
--
-- Needs 20261202120000_add_dealer_addresses.sql first.

create or replace view public.dealer_addresses_view as
select
  source_id,
  customer_code,
  synced_at,
  (raw->>'id')::numeric as "id",
  (raw->>'row_no')::numeric as "row_no",
  (raw->>'group_code')::numeric as "group_code",
  (raw->>'sub_group_code')::numeric as "sub_group_code",
  (raw->>'payment_terms')::numeric as "payment_terms",
  (raw->>'credit_limit')::numeric as "credit_limit",
  (raw->>'sales_employee_code')::numeric as "sales_employee_code",
  (raw->>'account_balance')::numeric as "account_balance",
  (raw->>'additional_trade_pct')::numeric as "additional_trade_pct",
  (raw->>'apd1_pct')::numeric as "apd1_pct",
  (raw->>'apd2_pct')::numeric as "apd2_pct",
  raw->>'customer_name' as "customer_name",
  raw->>'active' as "active",
  raw->>'alias_name' as "alias_name",
  raw->>'bp_type' as "bp_type",
  raw->>'sub_group_name' as "sub_group_name",
  raw->>'bill_to_address' as "bill_to_address",
  raw->>'bill_to_building' as "bill_to_building",
  raw->>'bill_to_street' as "bill_to_street",
  raw->>'bill_to_city' as "bill_to_city",
  raw->>'bill_to_zipcode' as "bill_to_zipcode",
  raw->>'bill_to_state' as "bill_to_state",
  raw->>'bill_to_country' as "bill_to_country",
  raw->>'ship_to_address' as "ship_to_address",
  raw->>'ship_to_building' as "ship_to_building",
  raw->>'ship_to_street' as "ship_to_street",
  raw->>'ship_to_city' as "ship_to_city",
  raw->>'ship_to_zipcode' as "ship_to_zipcode",
  raw->>'ship_to_state' as "ship_to_state",
  raw->>'ship_to_country' as "ship_to_country",
  raw->>'address_type' as "address_type",
  raw->>'contact_person' as "contact_person",
  raw->>'zone' as "zone",
  raw->>'selling_branch' as "selling_branch",
  raw->>'market_name' as "market_name",
  raw->>'cluster' as "cluster",
  raw->>'city_type' as "city_type",
  raw->>'sales_employee_name' as "sales_employee_name",
  raw->>'telephone_1' as "telephone_1",
  raw->>'mobile_no' as "mobile_no",
  raw->>'email' as "email",
  raw->>'pan_no' as "pan_no",
  raw->>'gst_no' as "gst_no",
  raw->>'msme_yes_no' as "msme_yes_no",
  raw->>'category' as "category",
  raw->>'uan_no' as "uan_no",
  raw->>'msme_registration_date' as "msme_registration_date",
  raw->>'msme_type_of_business' as "msme_type_of_business",
  raw->>'accounts_receivable_payable' as "accounts_receivable_payable",
  raw->>'additional_trade_applicable' as "additional_trade_applicable",
  raw->>'additional_trade_from' as "additional_trade_from",
  raw->>'additional_trade_to' as "additional_trade_to",
  raw->>'apd1_applicable' as "apd1_applicable",
  raw->>'apd2_applicable' as "apd2_applicable",
  raw->>'created_at' as "created_at",
  raw->>'updated_at' as "updated_at"
from public.dealer_addresses;

-- The view runs with its owner's rights, so keep the browser roles out, as on the table.
revoke all on public.dealer_addresses_view from anon, authenticated;
