-- Read-only reference copy of the Dealer records already maintained in the
-- separate "DUROPLY APP LAUNCHER" Supabase project's `customer_master` /
-- `customer_master_addresses` tables. This is NOT a login -- a row here has
-- no corresponding auth.users/profiles row until a Super Admin explicitly
-- creates one (via the existing "Add Dealer"/"Upload Excel" flow in
-- pages/SuperAdmin/UsersManagement/DealersPanel.jsx). It exists purely so a
-- Super Admin can browse the source data before deciding who actually gets
-- a portal login.
create table public.dealer_directory (
  customer_code text primary key,
  customer_name text not null,
  email text,
  mobile_no text,
  zone text,
  selling_branch text,
  market_name text,
  credit_limit numeric,
  synced_at timestamptz not null default now()
);

alter table public.dealer_directory enable row level security;
-- No policies: this table is intentionally unreachable from the anon/
-- authenticated roles the browser uses. Reads go through the manage-users
-- Edge Function's `list_dealer_directory` action (SUPERADMIN-checked
-- server-side), the same pattern already used for listing Admins/Dealers --
-- see supabase/functions/manage-users/index.ts.
