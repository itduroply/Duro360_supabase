// Backs the reply link in the query email a requester gets when an approver
// raises a query/doubt on their requisition instead of approving or
// rejecting it. Whoever opens the link is NOT signed in — the HMAC-signed,
// expiring token in the link is the authority, naming one requisition and
// one requester. See createQueryReplyToken()/verifyQueryReplyToken() in
// _shared/auth.ts, and the note on approval links there for why this needs
// --no-verify-jwt and a preview step before anything is written.
//
// Two actions:
//   preview — read-only; loads the request and its full query/reply history.
//   reply   — the actual reply, only after the human confirms on that page.

import { adminClient, json, serveWithCors, verifyQueryReplyToken, sendMailBestEffort } from "../_shared/credit/auth.ts";
import { buildQueryReplyEmail } from "../_shared/credit/requisitionEmail.ts";
import { currentApprovers } from "../_shared/credit/permanentApprovers.ts";
import { mailContext } from "../_shared/credit/notify.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  let payload: { token?: unknown; action?: unknown; message?: unknown };
  try {
    payload = await request.json();
  } catch {
    return json({ error: "Invalid request." }, 400);
  }

  const action = payload.action === "reply" ? "reply" : "preview";
  const claim = await verifyQueryReplyToken(payload.token);
  if (!claim) return json({ error: "This reply link is invalid or has expired. Please use your dashboard instead." }, 400);

  const admin = adminClient();

  const { data: req } = await admin.from("requisition")
    .select("requisition_id, requester_employee_id, assigned_to_employee_id, status, approval_stage, form_data, created_at")
    .eq("requisition_id", claim.requisitionId).maybeSingle();
  if (!req) return json({ error: "This request could not be found." }, 404);
  if (req.requester_employee_id !== claim.requesterEmployeeId) {
    return json({ error: "This link no longer matches this request." }, 403);
  }

  const { data: approver } = await admin.from("employee_profile")
    .select("employee_name, email").eq("employee_id", req.assigned_to_employee_id).maybeSingle();
  const { data: requesterProfile } = await admin.from("employee_profile")
    .select("employee_name").eq("employee_id", req.requester_employee_id).maybeSingle();

  const { data: threadRows } = await admin.from("requisition_query")
    .select("query_id, message_type, message, raised_by_employee_id, created_at")
    .eq("requisition_id", req.requisition_id).order("created_at", { ascending: true });

  const requisition = {
    ...(req.form_data ?? {}),
    id: req.requisition_id,
    status: req.status,
    requesterName: requesterProfile?.employee_name ?? "—",
    approverName: approver?.employee_name ?? "—",
    createdAt: req.created_at,
  };
  const thread = (threadRows ?? []).map((row) => ({
    id: row.query_id,
    type: row.message_type as "query" | "reply",
    message: row.message,
    by: row.message_type === "reply" ? requesterProfile?.employee_name ?? "—" : approver?.employee_name ?? "—",
    createdAt: row.created_at,
  }));

  if (action === "preview") return json({ requisition, thread, canReply: true });

  const message = typeof payload.message === "string" ? payload.message.trim() : "";
  if (!message) return json({ requisition, thread, canReply: true, error: "Enter a reply before sending." }, 400);

  const { error: insertError } = await admin.from("requisition_query").insert({
    requisition_id: req.requisition_id,
    message_type: "reply",
    message: message.slice(0, 2000),
    raised_by_employee_id: claim.requesterEmployeeId,
  });
  if (insertError) return json({ error: insertError.message }, 500);

  // Everyone who can act on the request now hears about the reply. Each gets
  // their own copy; the approvers at other levels are copied.
  const approvers = await currentApprovers(admin, req);
  const context = await mailContext(admin, req, null, [], approvers.map((p) => p.id));
  const mails = await Promise.all(approvers.map(async (person) => {
    if (!person.email) return { notified: false, error: `${person.name} has no email on file.` };
    try {
      const built = buildQueryReplyEmail(req.form_data ?? {}, person.name, requesterProfile?.employee_name ?? "", message, context.extra);
      return await sendMailBestEffort(person.email, built.subject, built.text, built.html, "reply-query-via-email", { cc: context.cc });
    } catch (err) {
      return { notified: false, error: String((err as Error)?.message ?? err) };
    }
  }));
  const mail = { notified: mails.some((m) => m.notified) };

  return json({
    message: "Reply sent. The request is back with the approver for review.",
    requisition,
    thread: [...thread, { id: crypto.randomUUID(), type: "reply", message, by: requesterProfile?.employee_name ?? "—", createdAt: new Date().toISOString() }],
    canReply: false,
    approverNotified: mail.notified,
  });
});
