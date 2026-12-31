// One-off: set the common password Duro@123 for every ACTIVE Employee login (Admin and Super Admin)
// and mark it as "must change on first login". Dealers are not touched.
//
// Without --apply it only lists who would be changed (a dry run). Run from D:\employee_portal\supabase:
//   node scripts/resetEmployeePasswords.js            (dry run: shows the count, changes nothing)
//   node scripts/resetEmployeePasswords.js --apply    (changes the passwords)
//
// Needs SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY in supabase/.env.

import 'dotenv/config';
import { createClient } from '@supabase/supabase-js';

const COMMON_PASSWORD = 'Duro@123';
const apply = process.argv.includes('--apply');

async function main() {
  const { SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY } = process.env;
  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
    console.error('Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY in supabase/.env.');
    process.exitCode = 1;
    return;
  }
  const admin = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } });

  const people = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await admin.from('profiles').select('id, name, email, role')
      .in('role', ['ADMIN', 'SUPERADMIN']).eq('status', 'ACTIVE').order('name').range(from, from + 999);
    if (error) throw new Error(error.message);
    people.push(...data);
    if (data.length < 1000) break;
  }

  console.log(`${people.length} active Employee logins (Admin + Super Admin).`);
  if (!apply) {
    console.log('Dry run: nothing changed. Run again with --apply to set Duro@123 for all of them.');
    return;
  }

  let done = 0;
  const failed = [];
  // Five at a time: each change hashes a password, so one by one is slow.
  for (let i = 0; i < people.length; i += 5) {
    await Promise.all(people.slice(i, i + 5).map(async (p) => {
      const { data: current } = await admin.auth.admin.getUserById(p.id);
      const { error } = await admin.auth.admin.updateUserById(p.id, {
        password: COMMON_PASSWORD,
        app_metadata: { ...(current?.user?.app_metadata ?? {}), must_change_password: true },
      });
      if (error) failed.push(`${p.name} <${p.email}>: ${error.message}`);
      else done += 1;
    }));
    process.stdout.write(`\r${done} done, ${failed.length} failed`);
  }
  console.log('');
  if (failed.length) {
    console.log('Failed:');
    failed.forEach((f) => console.log(`  ${f}`));
    process.exitCode = 1;
  }
}

main().catch((err) => {
  console.error(err.message);
  process.exitCode = 1;
});
