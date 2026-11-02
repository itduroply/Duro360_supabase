// One-off sync: reads every row of the separate "DUROPLY APP LAUNCHER"
// Supabase project's `customer_master` (+ `customer_master_addresses`, for
// mobile_no) and upserts them into this project's public.dealer_directory --
// a read-only reference table a Super Admin browses in Admins & Dealers ->
// Dealers (see pages/SuperAdmin/UsersManagement/DealersPanel.jsx). This does
// NOT create any login -- see scripts/createAdmin.js / the "Add Dealer" /
// "Upload Excel" flow for that.
//
// Requires, in addition to this project's own SUPABASE_URL/
// SUPABASE_SERVICE_ROLE_KEY (supabase/.env, same as every other script
// here): APP_LAUNCHER_URL and APP_LAUNCHER_SERVICE_ROLE_KEY for the source
// project. Pass those as environment variables at invocation time rather
// than adding them to supabase/.env -- this script is meant to be run
// on-demand, not to make the source project's credentials a standing part
// of this repo's configuration.
//
// Usage:
//   APP_LAUNCHER_URL="https://zzawutnztjfbdtvaohxm.supabase.co" \
//   APP_LAUNCHER_SERVICE_ROLE_KEY="..." \
//   node scripts/importDealerDirectory.js

import 'dotenv/config';
import { createClient } from '@supabase/supabase-js';

const PAGE_SIZE = 1000; // PostgREST's own max_rows cap (supabase/config.toml)

// Deliberately raw fetch rather than the supabase-js client: this project's
// PostgREST rejects supabase-js's default `Accept-Profile: public` header
// with "Could not find the table 'public.<table>' in the schema cache"
// (PGRST205) even though the same request without that header succeeds --
// a config quirk specific to this source project. Destination writes below
// use supabase-js as usual since duro_portal doesn't have this issue.
async function fetchAllRows(baseUrl, apiKey, table, select) {
  const rows = [];
  let from = 0;
  for (;;) {
    const url = `${baseUrl}/rest/v1/${table}?select=${select}`;
    const res = await fetch(url, {
      headers: { apikey: apiKey, Authorization: `Bearer ${apiKey}`, Range: `${from}-${from + PAGE_SIZE - 1}` },
    });
    if (!res.ok) throw new Error(`${table}: HTTP ${res.status} ${await res.text()}`);
    const data = await res.json();
    rows.push(...data);
    if (data.length < PAGE_SIZE) break;
    from += PAGE_SIZE;
  }
  return rows;
}

async function main() {
  const { SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, APP_LAUNCHER_URL, APP_LAUNCHER_SERVICE_ROLE_KEY } = process.env;

  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
    console.error('Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY. Copy supabase/.env.example to supabase/.env and fill them in.');
    process.exitCode = 1;
    return;
  }
  if (!APP_LAUNCHER_URL || !APP_LAUNCHER_SERVICE_ROLE_KEY) {
    console.error('Missing APP_LAUNCHER_URL or APP_LAUNCHER_SERVICE_ROLE_KEY environment variables.');
    process.exitCode = 1;
    return;
  }

  const duroPortal = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  console.log('Fetching customer_master...');
  const customers = await fetchAllRows(
    APP_LAUNCHER_URL,
    APP_LAUNCHER_SERVICE_ROLE_KEY,
    'customer_master',
    'customer_code,customer_name,email,zone,selling_branch,market_name,credit_limit'
  );
  console.log(`  ${customers.length} rows`);

  console.log('Fetching customer_master_addresses (for mobile_no)...');
  const addresses = await fetchAllRows(
    APP_LAUNCHER_URL,
    APP_LAUNCHER_SERVICE_ROLE_KEY,
    'customer_master_addresses',
    'customer_code,mobile_no'
  );
  console.log(`  ${addresses.length} rows`);

  // Multiple address rows can share a customer_code; take the first
  // non-empty mobile_no found for each.
  const mobileByCustomerCode = new Map();
  for (const row of addresses) {
    if (row.mobile_no && !mobileByCustomerCode.has(row.customer_code)) {
      mobileByCustomerCode.set(row.customer_code, row.mobile_no);
    }
  }

  const directoryRows = customers.map((c) => ({
    customer_code: c.customer_code,
    customer_name: c.customer_name,
    email: c.email,
    mobile_no: mobileByCustomerCode.get(c.customer_code) || null,
    zone: c.zone,
    selling_branch: c.selling_branch,
    market_name: c.market_name,
    credit_limit: c.credit_limit,
    synced_at: new Date().toISOString(),
  }));

  console.log(`Upserting ${directoryRows.length} rows into public.dealer_directory...`);
  // Chunked to stay well under any single-request payload/row limits.
  const CHUNK_SIZE = 500;
  for (let i = 0; i < directoryRows.length; i += CHUNK_SIZE) {
    const chunk = directoryRows.slice(i, i + CHUNK_SIZE);
    const { error } = await duroPortal.from('dealer_directory').upsert(chunk, { onConflict: 'customer_code' });
    if (error) {
      console.error(`Failed on chunk starting at row ${i}:`, error.message);
      process.exitCode = 1;
      return;
    }
    console.log(`  upserted rows ${i + 1}-${Math.min(i + CHUNK_SIZE, directoryRows.length)}`);
  }

  console.log('Done.');
}

main().catch((err) => {
  console.error('Import failed:', err.message);
  process.exitCode = 1;
});
