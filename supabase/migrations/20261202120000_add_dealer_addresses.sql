-- Read-only copy of every row of the "DUROPLY APP LAUNCHER" project's
-- `customer_master_addresses`. One customer can have many addresses, so this
-- is a separate table from dealer_directory. `raw` holds the complete source
-- row (every column), so no source column is lost. Filled by
-- scripts/importDealerAddresses.js.
create table public.dealer_addresses (
  source_id text primary key,       -- the source row's id
  customer_code text,
  raw jsonb not null,               -- full source row, all columns
  synced_at timestamptz not null default now()
);

create index dealer_addresses_customer_code_idx on public.dealer_addresses (customer_code);

-- Same rule as dealer_directory: no policy, so the browser cannot read it.
-- Reads go through an Edge Function with the service role.
alter table public.dealer_addresses enable row level security;
