// Receives calls from Kit19 when an approver replies on WhatsApp.
//
// Every call is saved in whatsapp_incoming_log, so the real format of Kit19's
// data can be read there.
//
// A tap on the Approve button carries the payload "approve:<token>", where the
// token is the same signed approval token the email link uses. The token is
// searched for in the whole body, so this works whatever field Kit19 puts it in.
// The decision itself is made by credit-approve-via-email, the function the
// email link already uses, so the rules are the same: the token is checked, the
// approver must still be active, and the request must still be waiting on them.
//
// Reject is not done here yet. It needs a reason, and a button carries none.
//
// Kit19 cannot send a Supabase login, so verify_jwt is off for this function
// (see supabase/config.toml). The signed token is the authority. The function
// always answers 200 so Kit19 does not keep retrying.
import { adminClient } from "../_shared/credit/auth.ts";

const TOKEN = /\b(approve|reject)[:_ -]+([A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})/i;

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
    const found = TOKEN.exec(text) ?? TOKEN.exec(body);
    if (!found) {
      result = "no approve or reject payload found";
    } else if (found[1].toLowerCase() === "reject") {
      result = "reject ignored: it needs a reason, so it is done in the portal";
    } else {
      const res = await fetch(`${Deno.env.get("SUPABASE_URL")}/functions/v1/credit-approve-via-email`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: found[2], action: "approve", remark: "Approved on WhatsApp" }),
        signal: AbortSignal.timeout(20000),
      });
      const answer = await res.text();
      result = `approve HTTP ${res.status}: ${answer.slice(0, 300)}`;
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
