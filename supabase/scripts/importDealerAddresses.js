// Copies every row of the "DUROPLY APP LAUNCHER" project's
// `customer_master_addresses` (all columns) into public.dealer_addresses.
// The full source row is stored in the `raw` jsonb column.
//
// Usage (PowerShell, from d:\employee_portal\supabase):
//   $env:APP_LAUNCHER_URL="https://zzawutnztjfbdtvaohxm.supabase.co"
//   $env:APP_LAUNCHER_SERVICE_ROLE_KEY="<key>"
//   node scripts/importDealerAddresses.js --inspect   # print columns + 3 sample rows, write nothing
//   node scripts/importDealerAddresses.js             # sync

import 'dotenv/config';
import { createClient } from '@supabase/supabase-js';

const PAGE_SIZE = 1000;
const CHUNK_SIZE = 100;

// Raw fetch, same reason as importDealerDirectory.js (PGRST205 with the
// supabase-js default Accept-Profile header on the source project).
async function fetchAllRows(baseUrl, apiKey, table) {
  const rows = [];
  let from = 0;
  for (;;) {
    const res = await fetch(`${baseUrl}/rest/v1/${table}?select=*`, {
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
  const inspect = process.argv.includes('--inspect');

  if (!APP_LAUNCHER_URL || !APP_LAUNCHER_SERVICE_ROLE_KEY) {
    console.error('Missing APP_LAUNCHER_URL or APP_LAUNCHER_SERVICE_ROLE_KEY.');
    process.exitCode = 1;
    return;
  }

  console.log('Fetching customer_master_addresses...');
  const rows = await fetchAllRows(APP_LAUNCHER_URL, APP_LAUNCHER_SERVICE_ROLE_KEY, 'customer_master_addresses');
  console.log(`  ${rows.length} rows`);
  if (rows.length === 0) return;

  const columns = Object.keys(rows[0]);
  console.log('Columns:', columns.join(', '));

  if (inspect) {
    console.log('Sample rows:');
    console.log(JSON.stringify(rows.slice(0, 3), null, 2));
    return;
  }

  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
    console.error('Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY (supabase/.env).');
    process.exitCode = 1;
    return;
  }
  if (!columns.includes('id')) {
    console.error('Source has no "id" column, so rows cannot be keyed. Run with --inspect and share the columns.');
    process.exitCode = 1;
    return;
  }

  const syncedAt = new Date().toISOString();
  const out = rows.map((r) => ({
    source_id: String(r.id),
    customer_code: r.customer_code ?? null,
    raw: r,
    synced_at: syncedAt,
  }));

  const db = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  console.log(`Upserting ${out.length} rows into public.dealer_addresses...`);
  for (let i = 0; i < out.length; i += CHUNK_SIZE) {
    // A chunk is tried up to 3 times: a dropped connection often works on the second go.
    let error;
    for (let attempt = 1; attempt <= 3; attempt += 1) {
      ({ error } = await db.from('dealer_addresses').upsert(out.slice(i, i + CHUNK_SIZE), { onConflict: 'source_id' }));
      if (!error) break;
      console.warn(`  chunk ${i + 1}: attempt ${attempt} failed (${error.message}${error.details ? ` | ${error.details}` : ''})`);
      await new Promise((r) => setTimeout(r, 1500 * attempt));
    }
    if (error) {
      console.error(`Failed on chunk starting at row ${i}:`, error.message);
      process.exitCode = 1;
      return;
    }
    console.log(`  upserted rows ${i + 1}-${Math.min(i + CHUNK_SIZE, out.length)}`);
  }

  // Rows removed in the source are removed here too: anything not touched in this run.
  const { error: delError, count } = await db
    .from('dealer_addresses')
    .delete({ count: 'exact' })
    .lt('synced_at', syncedAt);
  if (delError) {
    console.error('Cleanup failed:', delError.message);
    process.exitCode = 1;
    return;
  }
  console.log(`Removed ${count ?? 0} addresses no longer in the source.`);
  console.log('Done.');
}

main().catch((err) => {
  console.error('Import failed:', err.message);
  if (err.cause) console.error('Cause:', err.cause.code || '', err.cause.message || err.cause);
  process.exitCode = 1;
});
