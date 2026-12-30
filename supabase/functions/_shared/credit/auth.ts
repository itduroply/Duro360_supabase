import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

// Shared code for the credit approval functions (supabase/functions/credit-*).
//
// Ported from the standalone credit approval app. Three things differ from the
// original:
//  - Tables live in this project's `public` schema, not a DUROPLY schema.
//  - A caller is identified by this portal's own login. There is no App
//    Launcher session mapping.
//  - "Admin" means a portal Super Admin (profiles.role = SUPERADMIN). The
//    credit app's own Admin role is gone.

// Origins a browser may call these functions from. Set APP_ORIGIN (comma
// separated) to the portal's address. If it is not set, any origin is allowed,
// the same as manage-users.
const trimSlash = (origin: string) => (origin.endsWith("/") ? origin.slice(0, -1) : origin);

const CONFIGURED_ORIGINS = (Deno.env.get("APP_ORIGIN") ?? "")
  .split(",")
  .map((origin) => trimSlash(origin.trim()))
  .filter(Boolean);

// Where the Approve/Reject links in outgoing email point.
export function appOrigin() {
  return CONFIGURED_ORIGINS[0] ?? "http://localhost:5173";
}

const ALLOWED_ORIGINS = [
  "http://localhost:5173",
  "http://localhost:5174",
  "http://localhost:5175",
  ...CONFIGURED_ORIGINS,
];

const BASE_HEADERS = {
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
  "Access-Control-Max-Age": "86400",
  Vary: "Origin",
  "Content-Type": "application/json",
};

export function getCorsHeaders(request?: Request) {
  const origin = request?.headers.get("origin") ?? "";
  const allowOrigin = CONFIGURED_ORIGINS.length === 0
    ? "*"
    : ALLOWED_ORIGINS.includes(origin) ? origin : CONFIGURED_ORIGINS[0];
  return { ...BASE_HEADERS, "Access-Control-Allow-Origin": allowOrigin };
}

export const json = (body: unknown, status = 200, request?: Request) =>
  new Response(JSON.stringify(body), { status, headers: getCorsHeaders(request) });

/**
 * Deno.serve wrapper: answers the OPTIONS preflight and puts the right CORS
 * headers on whatever the handler returns, so handlers do not pass the request
 * into every json() call.
 */
export function serveWithCors(handler: (request: Request) => Response | Promise<Response>) {
  Deno.serve(async (request) => {
    const cors = getCorsHeaders(request);

    if (request.method === "OPTIONS") {
      return new Response("ok", { headers: cors });
    }

    let response: Response;
    try {
      response = await handler(request);
    } catch (error) {
      console.error(error);
      response = json({ error: "Unexpected server error." }, 500);
    }

    const headers = new Headers(response.headers);
    for (const [key, value] of Object.entries(cors)) headers.set(key, value);
    return new Response(response.body, { status: response.status, headers });
  });
}

// Service role client. It bypasses Row Level Security, so every function must
// check who is calling before it reads or writes anything.
export function adminClient() {
  return createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );
}

// The signed-in portal user for this request, or null. employee_profile
// .auth_user_id holds this same id, so no mapping step is needed.
export async function authenticatedUser(request: Request) {
  const token = request.headers.get("Authorization")?.replace("Bearer ", "");
  if (!token) return null;

  const admin = adminClient();
  const { data, error } = await admin.auth.getUser(token);
  if (error) return null;
  return data.user;
}

// A portal Super Admin. This replaces the credit app's own Admin role.
export async function isActiveAdmin(userId: string) {
  const admin = adminClient();
  const { data: profile } = await admin
    .from("profiles")
    .select("role, status")
    .eq("id", userId)
    .maybeSingle();
  return profile?.status === "ACTIVE" && profile.role === "SUPERADMIN";
}

export async function sha256(value: string) {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

// ────────────────────────────────────────────────────────────────
// Outgoing email
//
// Deliberately the same transport the App Launcher's Supabase auth email
// hook already uses in this project: a raw SMTP conversation over a direct
// TLS socket to Duroply's own mailbox. Duroply owns that mailbox, so there
// is no sending domain to verify with a third party — which is exactly why
// this is preferred over the Resend path in send-otp, whose
// RESEND_FROM_EMAIL is not even set on this project.
//
// Credentials come from the SMTP_* function secrets at runtime. Never
// hardcode them here.
// ────────────────────────────────────────────────────────────────

const SMTP_HOST = Deno.env.get("SMTP_HOST") ?? "";
const SMTP_PORT = Number(Deno.env.get("SMTP_PORT") ?? "465");
const SMTP_USER = Deno.env.get("SMTP_USER") ?? "";
const SMTP_PASS = Deno.env.get("SMTP_PASS") ?? "";
// The secret on this project is actually spelled SMTP_FORM_NAME (a typo that
// predates this code and that the launcher's hook silently falls back past).
// Read both spellings so whichever one is set wins.
const SMTP_FROM_NAME =
  Deno.env.get("SMTP_FROM_NAME") ?? Deno.env.get("SMTP_FORM_NAME") ?? "Duroply Credit Approvals";

// Deno's btoa is Latin-1 only; this survives UTF-8 in a password or name.
function b64(value: string) {
  return btoa(unescape(encodeURIComponent(value)));
}

// A file name inside a MIME header. Anything outside plain letters, digits
// and . _ ( ) - becomes an underscore, so quotes or line breaks cannot end
// the header early.
function mimeName(name: string) {
  return name.replace(/[^A-Za-z0-9 ._()-]/g, "_").slice(0, 150) || "attachment";
}

// Mail relay: when this project has no SMTP_* secrets, mail goes through the
// "send-mail" function on the App Launcher project, which holds the mailbox
// credentials (source: docs/app-launcher-send-mail/index.ts). The two secrets
// below are the relay's address and the shared secret it checks.
const MAIL_RELAY_URL = Deno.env.get("MAIL_RELAY_URL") ?? "";
const MAIL_RELAY_SECRET = Deno.env.get("MAIL_RELAY_SECRET") ?? "";

function hasSmtp() {
  return Boolean(SMTP_HOST && SMTP_USER && SMTP_PASS);
}

function hasRelay() {
  return Boolean(MAIL_RELAY_URL && MAIL_RELAY_SECRET);
}

// True when mail goes out over this project's own SMTP login. Only that path writes real To and Cc headers;
// the relay ignores Cc.
export function canCcNatively() {
  return hasSmtp();
}

export function isMailConfigured() {
  return hasSmtp() || hasRelay();
}

// A file to attach to a mail. base64 is the file's bytes.
export type MailFile = { name: string; type: string; base64: string };
// Extra recipients and files. Both are optional; a plain mail passes nothing.
export type MailExtra = { cc?: string[]; bcc?: string[]; attachments?: MailFile[] };

async function sendViaRelay(to: string, subject: string, text: string, html: string, extra: MailExtra) {
  // cc and attachments are sent along for a relay that understands them. A
  // relay that does not simply ignores the two keys and sends the plain mail.
  const res = await fetch(MAIL_RELAY_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-relay-secret": MAIL_RELAY_SECRET },
    body: JSON.stringify({
      to, subject, text, html,
      ...(extra.cc?.length ? { cc: extra.cc } : {}),
      ...(extra.bcc?.length ? { bcc: extra.bcc } : {}),
      ...(extra.attachments?.length
        ? { attachments: extra.attachments.map((f) => ({ filename: f.name, name: f.name, contentType: f.type, type: f.type, content: f.base64, base64: f.base64 })) }
        : {}),
    }),
    signal: AbortSignal.timeout(20000),
  });
  if (!res.ok) {
    const detail = await res.text().catch(() => "");
    throw new Error(`Mail relay failed (HTTP ${res.status}): ${detail.slice(0, 300)}`);
  }
}

export type MailOutcome = { notified: boolean; pending?: boolean; error?: string };

/**
 * Fires sendMail() without making the caller wait out a full SMTP round trip.
 * Same race-against-a-short-deadline shape submit-requisition already used
 * for its one email — pulled out here so process-requisition, approve-via-
 * email and the query/reply functions do not each reimplement it.
 */
export async function sendMailBestEffort(to: string | null | undefined, subject: string, text: string, html: string, logLabel: string, extra: MailExtra = {}): Promise<MailOutcome> {
  try {
    if (!to?.trim()) return { notified: false, error: "No email address on file." };
    if (!isMailConfigured()) return { notified: false, error: "SMTP is not configured on this project." };

    const send = sendMail(to.trim(), subject, text, html, extra);
    const settled = await Promise.race([
      send.then(() => ({ sent: true as const })).catch((err) => ({ failed: String(err?.message ?? err) })),
      new Promise<{ slow: true }>((resolve) => setTimeout(() => resolve({ slow: true }), 4000)),
    ]);

    if ("sent" in settled) {
      console.log(`[${logLabel}] email sent`);
      return { notified: true };
    }
    if ("failed" in settled) {
      console.error(`[${logLabel}] email failed:`, settled.failed);
      return { notified: false, error: settled.failed };
    }

    const background = send
      .then(() => console.log(`[${logLabel}] email sent (background)`))
      .catch((err) => console.error(`[${logLabel}] email failed (background):`, err));
    // @ts-ignore — EdgeRuntime is a Supabase runtime global, not in Deno's lib.
    if (typeof EdgeRuntime !== "undefined" && EdgeRuntime?.waitUntil) {
      // @ts-ignore — see above
      EdgeRuntime.waitUntil(background);
    }
    return { notified: true, pending: true };
  } catch (err) {
    console.error(`[${logLabel}] could not prepare email:`, err);
    return { notified: false, error: String((err as Error)?.message ?? err) };
  }
}

export async function sendMail(to: string, subject: string, text: string, html: string, extra: MailExtra = {}) {
  if (!isMailConfigured()) throw new Error("SMTP is not configured on this project.");
  // The To address never goes in Cc as well, and nobody is copied twice.
  const cc = [...new Set((extra.cc ?? []).map((a) => a.trim()).filter((a) => a && a.toLowerCase() !== to.toLowerCase()))];
  // Bcc: on the envelope only, never in a header, so the other recipients do not see it.
  const seen = new Set([to.toLowerCase(), ...cc.map((a) => a.toLowerCase())]);
  const bcc = [...new Set((extra.bcc ?? []).map((a) => a.trim()).filter((a) => a && !seen.has(a.toLowerCase())))];
  const attachments = extra.attachments ?? [];
  // Own SMTP secrets win; otherwise use the App Launcher relay.
  if (!hasSmtp()) return await sendViaRelay(to, subject, text, html, { cc, bcc, attachments });

  // Port 465 speaks TLS from the first byte (implicit TLS). Port 587 opens in
  // plain text and upgrades with STARTTLS before AUTH. SMTP_STARTTLS=true forces
  // the STARTTLS path on any port; by default 587 uses it and every other port
  // uses implicit TLS. connectTls on a STARTTLS-only port never completes its
  // handshake and times out, so this branch is what lets the project move
  // between a 465 server and a 587 one without touching the code again.
  const useStartTls = (Deno.env.get("SMTP_STARTTLS") ?? "").toLowerCase() === "true" || SMTP_PORT === 587;
  let conn: Deno.Conn = useStartTls
    ? await Deno.connect({ hostname: SMTP_HOST, port: SMTP_PORT })
    : await Deno.connectTls({ hostname: SMTP_HOST, port: SMTP_PORT });
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();

  // A socket write is allowed to accept only part of the buffer and report how
  // much it took. One conn.write() is therefore not "send this message" — it is
  // "send as much of it as you feel like". A one-line OTP always fits, which is
  // why the launcher's copy of this code has never been bitten, but a full HTML
  // approval mail is several kilobytes: a partial write there truncates the
  // message mid-DATA, the terminating sequence never arrives, and the server
  // simply waits for a message that is never finished.
  async function writeAll(bytes: Uint8Array) {
    let sent = 0;
    while (sent < bytes.length) {
      const n = await conn.write(bytes.subarray(sent));
      if (n <= 0) throw new Error("SMTP connection closed while sending.");
      sent += n;
    }
  }

  // The mirror-image problem on the way back. An SMTP reply can arrive split
  // across TCP segments, and EHLO's reply is several lines long, so a single
  // read() can return half of it. The other half would then be picked up as the
  // reply to the NEXT command, and every check after that compares against the
  // wrong text. A reply is complete when its last line starts with the status
  // code followed by a space (a hyphen means "more lines follow").
  async function read() {
    let reply = "";
    for (let attempt = 0; attempt < 64; attempt++) {
      const buf = new Uint8Array(4096);
      const n = await conn.read(buf);
      if (n === null) break;
      reply += decoder.decode(buf.subarray(0, n));
      if (/(?:^|\r\n)\d{3} [^\r\n]*\r\n$/.test(reply)) break;
    }
    return reply;
  }

  // Sends one CRLF-terminated line and checks the reply code, so a failed
  // step surfaces instead of the send silently going nowhere. Closing the
  // socket is the caller's job (exactly once, in the finally below) — a
  // close in here as well would throw BadResource on the second close and,
  // because a throw inside finally replaces the in-flight error, would hide
  // the real SMTP failure underneath it.
  async function cmd(line: string, okPrefixes: string[] = []) {
    await writeAll(encoder.encode(line + "\r\n"));
    const reply = await read();
    if (okPrefixes.length && !okPrefixes.some((prefix) => reply.startsWith(prefix))) {
      throw new Error(`SMTP step failed (${line.split(" ")[0]}): ${reply.trim()}`);
    }
    return reply;
  }

  try {
    await read(); // 220 greeting
    await cmd(`EHLO ${SMTP_HOST}`, ["250"]);
    if (useStartTls) {
      await cmd("STARTTLS", ["220"]);
      // The upgrade replaces the socket; the plain conn must not be used again.
      conn = await Deno.startTls(conn as Deno.TcpConn, { hostname: SMTP_HOST });
      // TLS resets the SMTP session, so EHLO has to be sent again before AUTH.
      await cmd(`EHLO ${SMTP_HOST}`, ["250"]);
    }
    await cmd("AUTH LOGIN", ["334"]);
    await cmd(b64(SMTP_USER), ["334"]);
    await cmd(b64(SMTP_PASS), ["235"]);
    await cmd(`MAIL FROM:<${SMTP_USER}>`, ["250"]);
    await cmd(`RCPT TO:<${to}>`, ["250", "251"]);
    // Cc recipients get the same copy. Each one must be on the envelope as
    // well as on the Cc header, or the server would not deliver to them.
    for (const address of cc) await cmd(`RCPT TO:<${address}>`, ["250", "251"]);
    for (const address of bcc) await cmd(`RCPT TO:<${address}>`, ["250", "251"]);
    await cmd("DATA", ["354"]);

    const boundary = `----DuroplyDMS${crypto.randomUUID().replace(/-/g, "")}`;
    // Date and Message-ID are not optional in practice. A message that arrives
    // without them looks machine-generated in the way spam does, and Gmail in
    // particular weighs that heavily — which matters here because some
    // approvers are on gmail.com rather than a duroply.com mailbox.
    const senderDomain = SMTP_USER.split("@")[1] ?? "duroply.com";
    // The text and HTML versions sit together in one multipart/alternative
    // part. With files to attach, that part and the files go inside an outer
    // multipart/mixed: that is how a mail client shows the files as
    // attachments while still rendering the HTML.
    const alternative = [
      `--${boundary}`,
      "Content-Type: text/plain; charset=UTF-8",
      "",
      text,
      "",
      `--${boundary}`,
      "Content-Type: text/html; charset=UTF-8",
      "",
      html,
      "",
      `--${boundary}--`,
    ];
    const mixed = `----DuroplyMixed${crypto.randomUUID().replace(/-/g, "")}`;
    const body = attachments.length === 0
      ? [`Content-Type: multipart/alternative; boundary="${boundary}"`, "", ...alternative]
      : [
        `Content-Type: multipart/mixed; boundary="${mixed}"`,
        "",
        `--${mixed}`,
        `Content-Type: multipart/alternative; boundary="${boundary}"`,
        "",
        ...alternative,
        "",
        ...attachments.flatMap((file) => [
          `--${mixed}`,
          `Content-Type: ${file.type || "application/octet-stream"}; name="${mimeName(file.name)}"`,
          "Content-Transfer-Encoding: base64",
          `Content-Disposition: attachment; filename="${mimeName(file.name)}"`,
          "",
          // A base64 body is limited to 76 characters a line.
          ...(file.base64.match(/.{1,76}/g) ?? []),
          "",
        ]),
        `--${mixed}--`,
      ];
    const message = [
      `From: ${SMTP_FROM_NAME} <${SMTP_USER}>`,
      `To: ${to}`,
      ...(cc.length ? [`Cc: ${cc.join(", ")}`] : []),
      `Subject: ${subject}`,
      `Date: ${new Date().toUTCString()}`,
      `Message-ID: <${crypto.randomUUID()}@${senderDomain}>`,
      "MIME-Version: 1.0",
      ...body,
      "",
      ".",
    ].join("\r\n");

    await cmd(message, ["250"]);
    await cmd("QUIT");
  } finally {
    try { conn.close(); } catch (_) { /* already gone */ }
  }
}

// ────────────────────────────────────────────────────────────────
// Approval links
//
// An approve/reject link in an email is opened by someone who is not signed
// in, so the link itself has to carry the authority. It is an HMAC-signed
// claim naming exactly one requisition and one approver, and it expires.
// Without the signature anyone could approve by guessing a requisition id.
//
// The link only ever loads a page — the actual approve/reject needs a second,
// deliberate click there. Outlook Safe Links and antivirus scanners fetch
// every URL in an inbound mail before the recipient sees it, so a link that
// acted on its own would be auto-triggered by the scanner.
// ────────────────────────────────────────────────────────────────

const APPROVAL_TOKEN_TTL_SECONDS = 7 * 24 * 60 * 60;

export type ApprovalClaim = { requisitionId: string; approverEmployeeId: number };

async function approvalKey() {
  const secret = Deno.env.get("APPROVAL_TOKEN_SECRET");
  if (!secret) throw new Error("APPROVAL_TOKEN_SECRET is not set.");
  return await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
}

// base64url, because the value travels in a query string.
function b64url(bytes: Uint8Array) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

function unb64url(value: string) {
  const padded = value.replaceAll("-", "+").replaceAll("_", "/") +
    "=".repeat((4 - (value.length % 4)) % 4);
  return Uint8Array.from(atob(padded), (char) => char.charCodeAt(0));
}

export async function createApprovalToken(claim: ApprovalClaim) {
  const payload = {
    r: claim.requisitionId,
    a: claim.approverEmployeeId,
    e: Math.floor(Date.now() / 1000) + APPROVAL_TOKEN_TTL_SECONDS,
  };
  const body = b64url(new TextEncoder().encode(JSON.stringify(payload)));
  const signature = await crypto.subtle.sign("HMAC", await approvalKey(), new TextEncoder().encode(body));
  return `${body}.${b64url(new Uint8Array(signature))}`;
}

export async function verifyApprovalToken(token: unknown): Promise<ApprovalClaim | null> {
  if (typeof token !== "string") return null;
  const [body, signature] = token.split(".");
  if (!body || !signature) return null;

  try {
    const valid = await crypto.subtle.verify(
      "HMAC",
      await approvalKey(),
      unb64url(signature),
      new TextEncoder().encode(body),
    );
    if (!valid) return null;

    const payload = JSON.parse(new TextDecoder().decode(unb64url(body)));
    if (typeof payload?.r !== "string" || typeof payload?.a !== "number") return null;
    if (typeof payload?.e !== "number" || payload.e <= Math.floor(Date.now() / 1000)) return null;
    if (payload?.t !== undefined && payload.t !== "approval") return null;
    return { requisitionId: payload.r, approverEmployeeId: payload.a };
  } catch {
    // Malformed base64, malformed JSON, missing secret — all mean "no".
    return null;
  }
}

// ────────────────────────────────────────────────────────────────
// Query-reply links
//
// Same shape and reasoning as the approval token above, but naming a
// requisition and its REQUESTER rather than an approver — this is what lets
// a requester reply to an approver's query straight from the email, without
// signing in. The `t: "query-reply"` tag keeps the two token kinds from being
// swapped for one another even though they share a secret and TTL.
// ────────────────────────────────────────────────────────────────

export type QueryReplyClaim = { requisitionId: string; requesterEmployeeId: number };

export async function createQueryReplyToken(claim: QueryReplyClaim) {
  const payload = {
    r: claim.requisitionId,
    u: claim.requesterEmployeeId,
    t: "query-reply",
    e: Math.floor(Date.now() / 1000) + APPROVAL_TOKEN_TTL_SECONDS,
  };
  const body = b64url(new TextEncoder().encode(JSON.stringify(payload)));
  const signature = await crypto.subtle.sign("HMAC", await approvalKey(), new TextEncoder().encode(body));
  return `${body}.${b64url(new Uint8Array(signature))}`;
}

export async function verifyQueryReplyToken(token: unknown): Promise<QueryReplyClaim | null> {
  if (typeof token !== "string") return null;
  const [body, signature] = token.split(".");
  if (!body || !signature) return null;

  try {
    const valid = await crypto.subtle.verify(
      "HMAC",
      await approvalKey(),
      unb64url(signature),
      new TextEncoder().encode(body),
    );
    if (!valid) return null;

    const payload = JSON.parse(new TextDecoder().decode(unb64url(body)));
    if (payload?.t !== "query-reply") return null;
    if (typeof payload?.r !== "string" || typeof payload?.u !== "number") return null;
    if (typeof payload?.e !== "number" || payload.e <= Math.floor(Date.now() / 1000)) return null;
    return { requisitionId: payload.r, requesterEmployeeId: payload.u };
  } catch {
    return null;
  }
}
