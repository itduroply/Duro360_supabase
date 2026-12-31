// A signed-in Employee sets their own password.
//
// Used on first login: every Employee starts with the common password Duro@123 and the flag
// app_metadata.must_change_password = true (set by scripts/resetEmployeePasswords.js and by
// manage-users for new Employees). The portal shows only the "Set your password" screen while the
// flag is on. This function sets the new password and turns the flag off.
//
// app_metadata is used because only the service role can write it: a user cannot clear the flag
// from the browser without really changing the password.
//
// POST { newPassword } -> { ok: true }. Needs the caller's session (verify_jwt = true).

import { adminClient, authenticatedUser, json, serveWithCors } from "../_shared/credit/auth.ts";

const COMMON_PASSWORD = "Duro@123";

function problem(password: string): string | null {
  if (password.length < 8) return "Use at least 8 characters.";
  if (password.length > 72) return "Use at most 72 characters.";
  if (!/[A-Za-z]/.test(password) || !/\d/.test(password)) return "Use at least one letter and one number.";
  if (password.toLowerCase() === COMMON_PASSWORD.toLowerCase()) return "Choose a password other than the common one.";
  return null;
}

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Your session has ended. Please log in again." }, 401);

  let body: { newPassword?: unknown };
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid request." }, 400);
  }
  const newPassword = String(body.newPassword ?? "");
  const why = problem(newPassword);
  if (why) return json({ error: why }, 400);

  const admin = adminClient();
  const { error } = await admin.auth.admin.updateUserById(caller.id, {
    password: newPassword,
    app_metadata: { ...(caller.app_metadata ?? {}), must_change_password: false },
  });
  if (error) return json({ error: error.message }, 400);
  return json({ ok: true });
});
