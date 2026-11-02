import { authenticatedUser, serveWithCors, adminClient, json, createQueryReplyToken, sendMailBestEffort } from "../_shared/credit/auth.ts";
import { buildQueryEmail } from "../_shared/credit/requisitionEmail.ts";
import { REQUISITION_COLUMNS, approveRequisition, levelOneEdit, notifyNextLevel } from "../_shared/credit/decision.ts";
import { checkAttachments } from "../_shared/credit/attachments.ts";
import { canActOn } from "../_shared/credit/permanentApprovers.ts";
import { mailContext, notifyRequesterDecision } from "../_shared/credit/notify.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405); const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const { requisitionId, action, reason, remark, queryMessage, proposedCreditLimit, proposedCreditDays, attachments } = await request.json(); if (!requisitionId || !["approve", "reject", "query"].includes(action)) return json({ error: "Invalid action." }, 400); const admin = adminClient();
  const { data: actor } = await admin.from("employee_profile").select("employee_id, employee_name, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle(); const { data: role } = actor ? await admin.from("mst_role").select("role_name").eq("role_id", actor.role_id).maybeSingle() : { data: null }; if (!actor?.is_active || role?.role_name !== "Approver") return json({ error: "Only active approvers can process requisitions." }, 403);
  const { data: req } = await admin.from("requisition").select(REQUISITION_COLUMNS).eq("requisition_id", requisitionId).maybeSingle(); if (!req || !["pending", "referred"].includes(req.status) || !(await canActOn(admin, req, actor.employee_id))) return json({ error: "This requisition is no longer assigned to you." }, 409);
  if (action === "approve") {
    const cleanRemark = typeof remark === "string" ? remark.trim() : "";
    if (!cleanRemark) return json({ error: "Remark is mandatory to approve a request." }, 400);
    // First level of a Permanent request: the approver may change the limit and days.
    const edit = levelOneEdit(req, { limit: proposedCreditLimit, days: proposedCreditDays }, actor.employee_name);
    if (!edit.ok) return json({ error: edit.error }, 400);
    const files = await checkAttachments(admin, requisitionId, attachments);
    if (!files.ok) return json({ error: files.error }, 400);
    const result = await approveRequisition(admin, req, actor.employee_id, cleanRemark, edit.patch, files.list);
    if (!result.ok) return json({ error: result.error }, result.status);
    const actorPerson = { id: actor.employee_id, name: actor.employee_name };
    // The figures as they now stand, for every mail below.
    const sent = edit.patch ? { ...req, form_data: { ...(req.form_data ?? {}), ...edit.patch } } : req;
    if (result.outcome === "approved") {
      // The decision is saved and on the requester's dashboard. The mail to the
      // requester, with the other approvers copied, is a second channel.
      const mail = await notifyRequesterDecision(admin, sent, actorPerson, { kind: "approved", remark: cleanRemark }, files.list, "process-requisition:approve");
      return json({ message: "Requisition approved.", requesterNotified: mail.notified, emailPending: mail.pending, emailError: mail.error });
    }

    // Permanent request below its last level: it now waits at the next level.
    // The next level is told the figures as they now stand, and the requester
    // is told the request moved up.
    const names = result.next.map((p) => p.name).join(", ");
    const [mail, requesterMail] = await Promise.all([
      notifyNextLevel(admin, sent, result, actor.employee_name, cleanRemark, files.list),
      notifyRequesterDecision(admin, sent, actorPerson, { kind: "forwarded", remark: cleanRemark, level: result.level, totalLevels: req.total_levels ?? 1, nextNames: result.next.map((p) => p.name) }, files.list, "process-requisition:forwarded"),
    ]);
    return json({
      message: `Approved. The request now goes to level ${result.level} (${names}).`,
      forwardedTo: names,
      nextLevelNotified: mail.notified,
      requesterNotified: requesterMail.notified,
      emailError: mail.error ?? requesterMail.error,
    });
  }

  // Reject mirrors approve: terminal status plus its own immutable audit row.
  if (action === "reject") {
    const cleanReason = typeof reason === "string" ? reason.trim() : "";
    if (!cleanReason) return json({ error: "Reason is mandatory to reject a request." }, 400);
    const files = await checkAttachments(admin, requisitionId, attachments);
    if (!files.ok) return json({ error: files.error }, 400);
    const { error: updateError } = await admin.from("requisition").update({ status: "rejected", updated_at: new Date().toISOString() }).eq("requisition_id", requisitionId);
    if (updateError) return json({ error: updateError.message }, 500);
    const { error } = await admin.from("requisition_rejection").insert({ requisition_id: requisitionId, requester_employee_id: req.requester_employee_id, rejected_by_employee_id: actor.employee_id, reason: cleanReason.slice(0, 1000), attachments: files.list });
    if (error) {
      // No audit row, so do not leave the request rejected without a record.
      await admin.from("requisition").update({ status: req.status, updated_at: new Date().toISOString() }).eq("requisition_id", requisitionId);
      return json({ error: error.message }, 500);
    }
    const mail = await notifyRequesterDecision(admin, req, { id: actor.employee_id, name: actor.employee_name }, { kind: "rejected", reason: cleanReason }, files.list, "process-requisition:reject");
    return json({ message: "Requisition rejected.", requesterNotified: mail.notified, emailPending: mail.pending, emailError: mail.error });
  }

  // Query: neither approves nor rejects. It parks a question against the same
  // request — status is left untouched so the request stays put on this
  // approver's inbox and can still be approved/rejected/queried again later,
  // once (or even before) the requester replies.
  if (action === "query") {
    const cleanQuery = typeof queryMessage === "string" ? queryMessage.trim() : "";
    if (!cleanQuery) return json({ error: "Enter a query or doubt before sending." }, 400);
    const files = await checkAttachments(admin, requisitionId, attachments);
    if (!files.ok) return json({ error: files.error }, 400);
    const { error } = await admin.from("requisition_query").insert({ requisition_id: requisitionId, message_type: "query", message: cleanQuery.slice(0, 2000), raised_by_employee_id: actor.employee_id, attachments: files.list });
    if (error) return json({ error: error.message }, 500);

    const { data: requester } = await admin.from("employee_profile").select("employee_name, email").eq("employee_id", req.requester_employee_id).maybeSingle();
    let mail: { notified: boolean; pending?: boolean; error?: string } = { notified: false, error: "Requester has no email on file." };
    if (requester?.email) {
      // The query is already saved. The email is a second channel, so a mail
      // problem (for example a missing token secret) must not fail the query.
      try {
        const token = await createQueryReplyToken({ requisitionId, requesterEmployeeId: req.requester_employee_id });
        // The other approvers are copied, and the approver's files go with it.
        const context = await mailContext(admin, req, actor.employee_id, files.list);
        const built = buildQueryEmail(req.form_data ?? {}, requester.employee_name, actor.employee_name, cleanQuery, token, context.extra);
        mail = await sendMailBestEffort(requester.email, built.subject, built.text, built.html, "process-requisition:query", { cc: context.cc, attachments: context.files });
      } catch (err) {
        console.error("[process-requisition:query] could not prepare the email:", err);
        mail = { notified: false, error: String((err as Error)?.message ?? err) };
      }
    }
    return json({ message: "Query sent to the requester.", requesterNotified: mail.notified, emailPending: mail.pending, emailError: mail.error });
  }

  // The action was checked above, so this is not reached.
  return json({ error: "Invalid action." }, 400);
});
