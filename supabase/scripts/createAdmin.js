// One-off CLI to create a single ADMIN login: a real Supabase Auth user
// (email + password, handled entirely by Supabase) plus its matching row in
// public.profiles (name, role, etc). Requires the service role key, so this
// only ever runs from a trusted machine/terminal -- never from the browser.
//
// Usage:
//   node scripts/createAdmin.js --name "Admin Name" --email admin@duroply.com --password "StrongPass123!"

import 'dotenv/config';
import { createClient } from '@supabase/supabase-js';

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
  const { name, email, password } = parseArgs(process.argv.slice(2));

  if (!name || !email || !password) {
    console.error('Usage: node scripts/createAdmin.js --name "Admin Name" --email admin@duroply.com --password "StrongPass123!"');
    process.exitCode = 1;
    return;
  }
  if (password.length < 8) {
    console.error('Password must be at least 8 characters.');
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
    role: 'ADMIN',
    status: 'ACTIVE',
  });

  if (profileError) {
    console.error('Auth user was created, but the profile row failed -- cleaning up:', profileError.message);
    await supabase.auth.admin.deleteUser(userId);
    process.exitCode = 1;
    return;
  }

  console.log(`Admin user created: ${normalizedEmail} (id: ${userId})`);
}

main().catch((err) => {
  console.error('Failed to create admin user:', err.message);
  process.exitCode = 1;
});
