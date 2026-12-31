// Employee login with work email + password (temporary, while OTP mail is unreliable).
//
// An Employee's Supabase login address is internal (e.g. e1024@employees.duroply.local); the work
// email is kept only in profiles.email. The browser sends the work email here and gets back the
// login address, then signs in with supabase.auth.signInWithPassword itself. Sign-in runs in the
// browser, not here, so Supabase's per-IP limit on wrong passwords applies to each person's own
// connection and not to this function's one shared address.
//
// POST { email } -> { loginEmail }. Public (verify_jwt = false in config.toml).
// Only an ACTIVE Admin or Super Admin is found. For an email with no login, a made-up address is
// returned, so the answer looks the same and the sign-in then fails with the usual "wrong email or
// password". An inactive login is refused, as the OTP login does.
//
// employee-login-otp stays deployed and unchanged, so the OTP login can come back later.

import { adminClient, json, serveWithCors, sha256 } from "../_shared/credit/auth.ts";

const EMPLOYEE_ROLES = ["ADMIN", "SUPERADMIN"];
const LOGIN_DENIED = "Login denied. Please contact Duroply.";

const normalize = (value: unknown) => String(value ?? "").trim().toLowerCase();
const looksLikeEmail = (value: string) => /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value) && value.length <= 254;

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  let body: { email?: unknown };
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid request." }, 400);
  }
  const email = normalize(body.email);
  if (!looksLikeEmail(email)) return json({ error: "Enter a valid email address." }, 400);

  const admin = adminClient();
  const { data } = await admin.from("profiles").select("id, email, role, status")
    .ilike("email", email.replace(/[%_\\]/g, "\\$&")).limit(5);
  const mine = (data ?? []).filter((p) => normalize(p.email) === email && EMPLOYEE_ROLES.includes(p.role));
  const person = mine.find((p) => p.status === "ACTIVE") ?? mine[0] ?? null;

  const madeUp = async () => ({ loginEmail: `nobody-${(await sha256(email)).slice(0, 16)}@employees.duroply.local` });
  if (!person) return json(await madeUp());
  if (person.status !== "ACTIVE") return json({ error: LOGIN_DENIED }, 403);

  const { data: authUser, error } = await admin.auth.admin.getUserById(person.id);
  if (error || !authUser?.user?.email) return json(await madeUp());
  return json({ loginEmail: authUser.user.email });
});
