// One-off CLI to create the first SUPERADMIN login. Needed because the
// manage-users Edge Function (which every later "create Admin"/"create
// Dealer" action goes through) only lets an existing SUPERADMIN call it --
// so the very first one has to be created from a trusted machine instead,
// the same way createAdmin.js already bootstraps a single ADMIN. Requires
// the service role key, so this only ever runs from a trusted
// machine/terminal -- never from the browser.
//
// Usage:
//   node scripts/createSuperAdmin.js --name "Super Admin" --email superadmin@duroply.com
//   node scripts/createSuperAdmin.js --name "Super Admin" --email superadmin@duroply.com --password "Test@123"

import 'dotenv/config';
import { createClient } from '@supabase/supabase-js';

const DEFAULT_PASSWORD = 'Test@123';

function parseArgs(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i].startsWith('--')) {
      args[argv[i].slice(2)] = argv[i + 1];
      i += 1;
    }
  }
  return args;
}

async function main() {
  const { name, email, password = DEFAULT_PASSWORD } = parseArgs(process.argv.slice(2));

  if (!name || !email) {
    console.error('Usage: node scripts/createSuperAdmin.js --name "Super Admin" --email superadmin@duroply.com [--password "Test@123"]');
    process.exitCode = 1;
    return;
  }
  if (password.length < 6) {
    console.error('Password must be at least 6 characters.');
    process.exitCode = 1;
    return;
  }

  const { SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY } = process.env;
  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
    console.error('Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY. Copy supabase/.env.example to supabase/.env and fill them in.');
    process.exitCode = 1;
    return;
  }

  const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const normalizedEmail = email.toLowerCase().trim();

  const { data: created, error: createError } = await supabase.auth.admin.createUser({
    email: normalizedEmail,
    password,
    email_confirm: true,
  });

  if (createError) {
    console.error('Failed to create auth user:', createError.message);
    process.exitCode = 1;
    return;
  }

  const userId = created.user.id;

  const { error: profileError } = await supabase.from('profiles').insert({
    id: userId,
    email: normalizedEmail,
    name,
    role: 'SUPERADMIN',
    status: 'ACTIVE',
  });

  if (profileError) {
    console.error('Auth user was created, but the profile row failed -- cleaning up:', profileError.message);
    await supabase.auth.admin.deleteUser(userId);
    process.exitCode = 1;
    return;
  }

  console.log(`Super Admin created: ${normalizedEmail} / ${password} (id: ${userId})`);
}

main().catch((err) => {
  console.error('Failed to create super admin user:', err.message);
  process.exitCode = 1;
});
