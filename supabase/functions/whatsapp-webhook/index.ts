// Receives calls from Kit19 when an approver replies on WhatsApp.
//
// Every call is saved in whatsapp_incoming_log, so the real format of Kit19's
// data can be read there.
//
// A tap on the Approve button carries the payload "approve:<code>". The code is
// the short random code saved in whatsapp_message_log.reply_code when the
// message was sent (see _shared/credit/whatsapp.ts). The payload is searched
// for in the whole body, so this works whatever field Kit19 puts it in.
//
// Before acting, the webhook checks that:
//   - the code belongs to a message that was sent,
//   - the code has not been used and is not older than 7 days,
//   - the body names the same mobile number the message was sent to.
// It then makes the signed approval token for that request and approver, and
// the decision is made by credit-approve-via-email, the function the email link
// already uses. So the rules are the same: the approver must still be active,
// and the request must still be waiting on them.
//
// The older payload "approve:<signed token>" is still accepted.
//
// Reject is not done here yet. It needs a reason, and a button carries none.
//
// Kit19 cannot send a Supabase login, so verify_jwt is off for this function
// (see supabase/config.toml). The secret reply code and the sender number are
// the authority. The function
// always answers 200 so Kit19 does not keep retrying.
import { adminClient, createApprovalToken } from "../_shared/credit/auth.ts";

const TOKEN = /\b(approve|reject)[:_ -]+([A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})/i;
const CODE = /\b(approve|reject):([A-Za-z0-9]{16})\b/i;
const CODE_LIFETIME_MS = 7 * 24 * 60 * 60 * 1000;

// deno-lint-ignore no-explicit-any
type Admin = any;

// Sends the decision to credit-approve-via-email and returns a short result.
async function approveWithToken(token: string): Promise<{ ok: boolean; result: string }> {
  const res = await fetch(`${Deno.env.get("SUPABASE_URL")}/functions/v1/credit-approve-via-email`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token, action: "approve", remark: "Approved on WhatsApp" }),
    signal: AbortSignal.timeout(20000),
  });
  const answer = await res.text();
  return { ok: res.ok, result: `approve HTTP ${res.status}: ${answer.slice(0, 300)}` };
}

// Finds the message by its reply code, runs the checks, then approves.
async function approveByCode(admin: Admin, code: string, text: string): Promise<string> {
  const { data: msg, error } = await admin.from("whatsapp_message_log")
    .select("whatsapp_message_log_id, requisition_id, approver_employee_id, to_number, status, created_at, replied_at")
    .eq("reply_code", code).maybeSingle();
  if (error) return `lookup failed: ${error.message}`;
  if (!msg || msg.status !== "sent") return "unknown reply code";
  if (msg.replied_at) return "reply code already used";
  if (Date.now() - new Date(msg.created_at).getTime() > CODE_LIFETIME_MS) return "reply code expired";
  if (!msg.requisition_id || !msg.approver_employee_id) return "message has no request or approver";

  // The tap must come from the number the message went to. The last 10 digits
  // are compared, so 91XXXXXXXXXX, +91 XXXXXXXXXX and XXXXXXXXXX all match.
  const last10 = String(msg.to_number ?? "").replace(/\D/g, "").slice(-10);
  const numbersInBody = text.replace(/[\s+-]/g, "").match(/\d{10,13}/g) ?? [];
  if (last10.length !== 10 || !numbersInBody.some((n) => n.slice(-10) === last10)) {
    return "sender number does not match the approver";
  }

  const token = await createApprovalToken({ requisitionId: msg.requisition_id, approverEmployeeId: msg.approver_employee_id });
  const outcome = await approveWithToken(token);
  if (outcome.ok) {
    await admin.from("whatsapp_message_log")
      .update({ replied_at: new Date().toISOString(), reply_action: "approve" })
      .eq("whatsapp_message_log_id", msg.whatsapp_message_log_id);
  }
  return outcome.result;
}

Deno.serve(async (request) => {
  let result = "saved only";
  const admin = adminClient();
  let logId: number | null = null;
  try {
    const url = new URL(request.url);
    const headers: Record<string, string> = {};
    request.headers.forEach((value, key) => {
      // Do not store login or secret headers.
      if (!/^(authorization|apikey|cookie|x-forwarded|cf-)/i.test(key)) headers[key] = value;
    });
    // Decoded text, so a token inside an encoded value is still found.
    const body = (await request.text()).slice(0, 20000);
    const { data, error } = await admin.from("whatsapp_incoming_log").insert({
      method: request.method,
      query: url.search,
      headers,
      body,
    }).select("whatsapp_incoming_log_id").single();
    if (error) console.error("[whatsapp-webhook] could not save:", error.message);
    else logId = data.whatsapp_incoming_log_id;

    let text = body;
    try { text = decodeURIComponent(body.replace(/\+/g, " ")); } catch { /* keep the raw text */ }
    const byCode = CODE.exec(text) ?? CODE.exec(body);
    const byToken = byCode ? null : (TOKEN.exec(text) ?? TOKEN.exec(body));
    const action = (byCode ?? byToken)?.[1].toLowerCase();
    if (!action) {
      result = "no approve or reject payload found";
    } else if (action === "reject") {
      result = "reject ignored: it needs a reason, so it is done in the portal";
    } else if (byCode) {
      result = await approveByCode(admin, byCode[2], text);
    } else {
      result = (await approveWithToken(byToken![2])).result;
    }
  } catch (err) {
    result = `error: ${String((err as Error)?.message ?? err)}`;
    console.error("[whatsapp-webhook] failed:", err);
  }
  if (logId !== null) {
    await admin.from("whatsapp_incoming_log").update({ result }).eq("whatsapp_incoming_log_id", logId);
  }
  return new Response(JSON.stringify({ received: true }), { status: 200, headers: { "Content-Type": "application/json" } });
});
