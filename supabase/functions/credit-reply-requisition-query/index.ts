// Lets a signed-in Requester reply, from their own dashboard, to a query an
// Approver raised on one of their requisitions. Mirrors reply-query-via-email
// (the no-login counterpart reached from the query email) — same insert, same
// notify-the-approver step, different way of establishing who is replying.

import { authenticatedUser, serveWithCors, adminClient, json, sendMailBestEffort } from "../_shared/credit/auth.ts";
import { buildQueryReplyEmail } from "../_shared/credit/requisitionEmail.ts";
import { checkAttachments } from "../_shared/credit/attachments.ts";
import { currentApprovers } from "../_shared/credit/permanentApprovers.ts";
import { mailContext } from "../_shared/credit/notify.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);

  const { requisitionId, message, attachments } = await request.json();
  const cleanMessage = typeof message === "string" ? message.trim() : "";
  if (!requisitionId || !cleanMessage) return json({ error: "Enter a reply before sending." }, 400);

  const admin = adminClient();
  const { data: requester } = await admin.from("employee_profile")
    .select("employee_id, employee_name, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!requester?.is_active) return json({ error: "Your employee profile is inactive." }, 403);

  const { data: req } = await admin.from("requisition")
    .select("requisition_id, requester_employee_id, assigned_to_employee_id, approval_stage, form_data")
    .eq("requisition_id", requisitionId).maybeSingle();
  if (!req || req.requester_employee_id !== requester.employee_id) {
    return json({ error: "This request does not belong to you." }, 403);
  }

  const files = await checkAttachments(admin, requisitionId, attachments);
  if (!files.ok) return json({ error: files.error }, 400);

  const { error } = await admin.from("requisition_query").insert({
    requisition_id: requisitionId,
    message_type: "reply",
    message: cleanMessage.slice(0, 2000),
    raised_by_employee_id: requester.employee_id,
    attachments: files.list,
  });
  if (error) return json({ error: error.message }, 500);

  // Everyone who can act on the request now hears about the reply: the one
  // approver of a Temporary request, or every approver at the current level.
  // Each gets their own copy, with the requester's files attached, so nobody
  // is copied on top of that.
  const approvers = await currentApprovers(admin, req);
  const context = await mailContext(admin, req, null, files.list, approvers.map((p) => p.id));
  const extra = { ...context.extra, copiedTo: context.cc.length ? context.extra.copiedTo : [] };
  const mails = await Promise.all(approvers.map(async (approver) => {
    if (!approver.email) return { notified: false, pending: false, error: `${approver.name} has no email on file.` };
    try {
      const built = buildQueryReplyEmail(req.form_data ?? {}, approver.name, requester.employee_name, cleanMessage, extra);
      return await sendMailBestEffort(approver.email, built.subject, built.text, built.html, "reply-requisition-query", { cc: context.cc, attachments: context.files });
    } catch (err) {
      return { notified: false, pending: false, error: String((err as Error)?.message ?? err) };
    }
  }));
  const mail = { notified: mails.some((m) => m.notified), pending: mails.some((m) => m.pending), error: mails.find((m) => m.error)?.error };

  return json({ message: "Reply sent. The request is back with the approver for review.", approverNotified: mail.notified, emailPending: mail.pending, emailError: mail.error });
});
