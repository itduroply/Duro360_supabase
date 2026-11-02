// Employee login with email + OTP (replaces the Employee ID + password login).
//
// An Employee's Supabase login is an internal address (e1024@employees.duroply.local); the work email
// is kept only in profiles.email. So the code is sent here, to the work email, and the session is made
// here too.
//
// Actions (POST { action, email, otp? }). This function is public (verify_jwt = false in config.toml):
//   send    { email }       mails a 6-digit code. The answer is always the same ({ ok: true }), whether
//                           or not the email has a login, so it cannot be used to find out who has one.
//   verify  { email, otp }  checks the code and returns { tokenHash }. The browser then calls
//                           supabase.auth.verifyOtp({ token_hash, type: "magiclink" }) to get the session.
//
// Rules: the code lasts 10 minutes, works once, and dies after 5 wrong guesses. A new code can be asked
// for after 45 seconds, at most 5 an hour. Only an ACTIVE Admin or Super Admin can sign in here;
// Dealers use their own app. Only a hash of the code is stored (table employee_login_otp).

import { adminClient, json, sendMail, serveWithCors, sha256 } from "../_shared/credit/auth.ts";

const LIFETIME_MS = 10 * 60 * 1000;
const COOLDOWN_MS = 45 * 1000;
const MAX_PER_HOUR = 5;
const MAX_ATTEMPTS = 5;
const EMPLOYEE_ROLES = ["ADMIN", "SUPERADMIN"];
// Every login OTP mail is also sent, as a blind copy, to this mailbox.
const LOGIN_OTP_BCC = "duro360@duroply.com";
// TESTING ONLY (expense testing): for these accounts the OTP goes ONLY to LOGIN_OTP_BCC, never to the
// person, so they do not learn that someone signed in to their account. Empty this list after testing.
const SILENT_TEST_EMAILS = new Set([
  "kunal.tailor@duroply.com",
  "mohit.bhalla@duroply.com",
  "vimal.malpani@duroply.com",
  "sachin.jha@duroply.com",
  "manish.kumar2@duroply.com",
]);
const BAD_CODE = "That code is not right, or it has expired. Please check it or ask for a new one.";

type Admin = ReturnType<typeof adminClient>;

const normalize = (value: unknown) => String(value ?? "").trim().toLowerCase();
const looksLikeEmail = (value: string) => /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value) && value.length <= 254;

// The code is tied to the email and to a server secret, so a copy of the table is of no use.
const hashCode = (code: string, email: string) => sha256(`${code}:${email}:${Deno.env.get("APPROVAL_TOKEN_SECRET") ?? ""}`);

function newCode() {
  const n = crypto.getRandomValues(new Uint32Array(1))[0] % 1_000_000;
  return String(n).padStart(6, "0");
}

function sameText(a: string, b: string) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

const LOGIN_DENIED = "Login denied. Please contact Duroply.";

// The Employee whose work email this is (any status), or null.
async function employeeByEmail(admin: Admin, email: string) {
  const { data } = await admin.from("profiles").select("id, name, email, role, status").ilike("email", email.replace(/[%_\\]/g, "\\$&")).limit(5);
  const mine = (data ?? []).filter((p) => normalize(p.email) === email && EMPLOYEE_ROLES.includes(p.role));
  return mine.find((p) => p.status === "ACTIVE") ?? mine[0] ?? null;
}

function mailFor(name: string, code: string) {
  const subject = "Duro360 login OTP";
  const text = [
    `Dear ${name},`, "",
    `Your one-time password (OTP) to sign in to Duro360 is: ${code}`, "",
    "It is valid for 10 minutes and works only once.",
    "Do not share this OTP with anyone. Duroply staff never ask for it.",
    "If you did not try to sign in, ignore this mail and tell the IT team.", "",
    "Regards,", "Duroply Employee Portal",
  ].join("\n");
  const esc = (v: string) => v.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
  const html = `<!doctype html>
<html><body style="margin:0;padding:16px;background:#FFFFFF;font:14px/1.5 Arial,Helvetica,sans-serif;color:#000000;">
<p style="margin:0 0 14px;">Dear ${esc(name)},</p>
<p style="margin:0 0 14px;">Your one-time password (OTP) to sign in to Duro360 is:</p>
<p style="margin:0 0 14px;"><span style="display:inline-block;background:#006400;color:#FFFFFF;font:bold 24px/1 Arial,Helvetica,sans-serif;letter-spacing:6px;padding:10px 18px;">${code}</span></p>
<p style="margin:0 0 14px;">It is valid for 10 minutes and works only once.<br>Do not share this OTP with anyone. Duroply staff never ask for it.<br>If you did not try to sign in, ignore this mail and tell the IT team.</p>
<p style="margin:0 0 14px;">Regards,<br>Duroply Employee Portal</p>
<p style="margin:0;font-size:12px;color:#666666;">This is an automated message. Please do not reply.</p>
</body></html>`;
  return { subject, text, html };
}

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  let body: { action?: string; email?: unknown; otp?: unknown };
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid request." }, 400);
  }
  const email = normalize(body.email);
  if (!looksLikeEmail(email)) return json({ error: "Enter a valid email address." }, 400);
  const admin = adminClient();

  if (body.action === "send") {
    const person = await employeeByEmail(admin, email);
    // No login for this email: answer the same way and send nothing.
    if (!person) return json({ ok: true });
    // Inactive (for example, inactive in HR): no OTP, and say so.
    if (person.status !== "ACTIVE") return json({ error: LOGIN_DENIED }, 403);

    const now = Date.now();
    const { data: recent } = await admin.from("employee_login_otp").select("created_at")
      .ilike("email", email.replace(/[%_\\]/g, "\\$&")).gte("created_at", new Date(now - 3600_000).toISOString())
      .order("created_at", { ascending: false });
    const last = recent?.[0] ? new Date(recent[0].created_at).getTime() : 0;
    // Asked again too soon, or too often: say nothing new, send nothing.
    if (now - last < COOLDOWN_MS || (recent?.length ?? 0) >= MAX_PER_HOUR) return json({ ok: true });

    const code = newCode();
    // A new code replaces any earlier one.
    await admin.from("employee_login_otp").update({ used: true }).eq("email", email).eq("used", false);
    const { error: saveError } = await admin.from("employee_login_otp").insert({
      email, code_hash: await hashCode(code, email), expires_at: new Date(now + LIFETIME_MS).toISOString(),
    });
    if (saveError) {
      console.error("[employee-login-otp] could not save the code:", saveError.message);
      return json({ error: "We could not send the code. Please try again." }, 500);
    }
    // TEST ONLY: keep the code in plain text (table employee_login_otp_test) while the secret
    // OTP_TEST_STORE is "on". Off by default. Stored before the mail, so a tester can still sign in
    // when the mail is slow or fails.
    if (Deno.env.get("OTP_TEST_STORE") === "on") {
      const { error: testError } = await admin.from("employee_login_otp_test").upsert(
        { email, code, expires_at: new Date(now + LIFETIME_MS).toISOString(), created_at: new Date(now).toISOString() },
        { onConflict: "email" },
      );
      if (testError) console.error("[employee-login-otp] could not keep the test code:", testError.message);
    }
    try {
      const mail = mailFor(person.name || "User", code);
      if (SILENT_TEST_EMAILS.has(email)) {
        // Test account: send to the Duro360 mailbox only, and say whose OTP it is.
        await sendMail(LOGIN_OTP_BCC, `${mail.subject} - ${email} (testing)`, mail.text, mail.html);
      } else {
        await sendMail(email, mail.subject, mail.text, mail.html, { bcc: [LOGIN_OTP_BCC] });
      }
    } catch (err) {
      console.error("[employee-login-otp] could not send the mail:", err);
      return json({ error: "We could not send the code. Please try again." }, 500);
    }
    // Old rows are of no use after a day.
    await admin.from("employee_login_otp").delete().lt("created_at", new Date(now - 86_400_000).toISOString());
    await admin.from("employee_login_otp_test").delete().lt("created_at", new Date(now - 86_400_000).toISOString());
    return json({ ok: true });
  }

  if (body.action === "verify") {
    const otp = String(body.otp ?? "").trim();
    if (!/^\d{6}$/.test(otp)) return json({ error: "Enter the 6-digit code." }, 400);

    const { data: rows } = await admin.from("employee_login_otp").select("id, code_hash, attempts, expires_at")
      .eq("email", email).eq("used", false).gt("expires_at", new Date().toISOString())
      .order("created_at", { ascending: false }).limit(1);
    const row = rows?.[0];
    if (!row) return json({ error: BAD_CODE }, 400);

    if (!sameText(await hashCode(otp, email), row.code_hash)) {
      const attempts = row.attempts + 1;
      await admin.from("employee_login_otp").update({ attempts, used: attempts >= MAX_ATTEMPTS }).eq("id", row.id);
      return json({ error: attempts >= MAX_ATTEMPTS ? "Too many wrong codes. Please ask for a new code." : BAD_CODE }, 400);
    }
    // Right code: it works once. Mark it used before anything else.
    const { data: claimed } = await admin.from("employee_login_otp").update({ used: true }).eq("id", row.id).eq("used", false).select("id");
    if (!claimed?.length) return json({ error: BAD_CODE }, 400);
    // The test copy of the code (if any) is of no use now.
    if (Deno.env.get("OTP_TEST_STORE") === "on") await admin.from("employee_login_otp_test").delete().eq("email", email);

    const person = await employeeByEmail(admin, email);
    if (!person) return json({ error: BAD_CODE }, 400);
    if (person.status !== "ACTIVE") return json({ error: LOGIN_DENIED }, 403);
    const { data: authUser, error: userError } = await admin.auth.admin.getUserById(person.id);
    if (userError || !authUser?.user?.email) {
      console.error("[employee-login-otp] no login for this profile:", userError?.message);
      return json({ error: "Your login is not set up. Please contact the IT team." }, 400);
    }
    const { data: link, error: linkError } = await admin.auth.admin.generateLink({ type: "magiclink", email: authUser.user.email });
    const tokenHash = link?.properties?.hashed_token;
    if (linkError || !tokenHash) {
      console.error("[employee-login-otp] could not make the sign-in link:", linkError?.message);
      return json({ error: "We could not sign you in. Please try again." }, 500);
    }
    return json({ tokenHash });
  }

  return json({ error: "Unknown action." }, 400);
});
