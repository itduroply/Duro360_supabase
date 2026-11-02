// Backs the approve/reject links in the email an approver gets when a
// requisition is routed to them.
//
// Whoever opens that link is NOT signed in, so this function must be deployed
// with --no-verify-jwt. All of its authority comes from the HMAC-signed,
// expiring token in the link, which names exactly one requisition and one
// approver — see createApprovalToken()/verifyApprovalToken() in _shared/auth.ts.
//
// Four actions:
//   preview  — read-only; what the landing page loads first so it can show the
//              request and say whether it is still actionable. Deliberately
//              harmless, because Outlook Safe Links and antivirus scanners
//              fetch the link before the recipient ever sees the mail.
//   approve  — the real decision, only after the human confirms on that page.
//   reject   — same, the other way.
//   query    — neither: parks a question against the request and emails the
//              requester a reply link. Does not touch requisition.status, so
//              this same link stays usable afterwards for approve/reject too.

import { adminClient, json, serveWithCors, verifyApprovalToken, createQueryReplyToken, sendMailBestEffort } from "../_shared/credit/auth.ts";
import { buildQueryEmail } from "../_shared/credit/requisitionEmail.ts";
import { REQUISITION_COLUMNS, approveRequisition, notifyNextLevel } from "../_shared/credit/decision.ts";
import { canActOn } from "../_shared/credit/permanentApprovers.ts";
import { mailContext, notifyRequesterDecision } from "../_shared/credit/notify.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  let payload: { token?: unknown; action?: unknown; reason?: unknown; remark?: unknown; queryMessage?: unknown };
  try {
    payload = await request.json();
  } catch {
    return json({ error: "Invalid request." }, 400);
  }

  const action = payload.action === "approve" || payload.action === "reject" || payload.action === "query" ? payload.action : "preview";
  const claim = await verifyApprovalToken(payload.token);
  if (!claim) return json({ error: "This approval link is invalid or has expired. Please use your dashboard instead." }, 400);

  const admin = adminClient();

  const { data: req } = await admin.from("requisition")
    .select(`${REQUISITION_COLUMNS}, created_at`)
    .eq("requisition_id", claim.requisitionId).maybeSingle();
  if (!req) return json({ error: "This request could not be found." }, 404);

  // The link is only as good as the approver's standing today: someone who has
  // been deactivated or moved off the Approver role cannot action a request
  // just because an old email is still sitting in their inbox.
  const { data: approver } = await admin.from("employee_profile")
    .select("employee_id, employee_name, role_id, is_active")
    .eq("employee_id", claim.approverEmployeeId).maybeSingle();
  const { data: approverRole } = approver
    ? await admin.from("mst_role").select("role_name, is_active").eq("role_id", approver.role_id).maybeSingle()
    : { data: null };
  if (!approver?.is_active || approverRole?.role_name !== "Approver" || !approverRole.is_active) {
    return json({ error: "Your approver access is no longer active. Please contact your administrator." }, 403);
  }

  const { data: requesterProfile } = await admin.from("employee_profile")
    .select("employee_name").eq("employee_id", req.requester_employee_id).maybeSingle();

  const requisition = {
    ...(req.form_data ?? {}),
    id: req.requisition_id,
    status: req.status,
    approvalStage: req.approval_stage ?? 1,
    requesterName: requesterProfile?.employee_name ?? "—",
    approverName: approver.employee_name,
    createdAt: req.created_at,
  };

  const { data: threadRows } = await admin.from("requisition_query")
    .select("query_id, message_type, message, raised_by_employee_id, created_at")
    .eq("requisition_id", req.requisition_id).order("created_at", { ascending: true });
  const thread = (threadRows ?? []).map((row) => ({
    id: row.query_id,
    type: row.message_type as "query" | "reply",
    message: row.message,
    by: row.message_type === "reply" ? requesterProfile?.employee_name ?? "—" : approver.employee_name,
    createdAt: row.created_at,
  }));

  // Still theirs to decide? A request that was reassigned, and an
  // already-actioned request is terminal, so an old link stops working on its
  // own — that is what makes each link effectively single-use.
  const isOpenForThisApprover =
    ["pending", "referred"].includes(req.status) && await canActOn(admin, req, claim.approverEmployeeId);

  if (!isOpenForThisApprover) {
    const already = req.status === "approved"
      ? "This request has already been approved. No further action is needed."
      : req.status === "rejected"
        ? "This request has already been rejected. No further action is needed."
        : "This request is no longer waiting on you — it may have been reassigned or already actioned.";
    return json({ requisition, thread, canAct: false, error: already }, action === "preview" ? 200 : 409);
  }

  if (action === "preview") return json({ requisition, thread, canAct: true });

  const now = new Date().toISOString();

  if (action === "approve") {
    const remark = typeof payload.remark === "string" ? payload.remark.trim() : "";
    if (!remark) return json({ requisition, thread, canAct: true, error: "Remark is mandatory to approve a request." }, 400);

    const result = await approveRequisition(admin, req, claim.approverEmployeeId, remark);
    if (!result.ok) return json({ error: result.error }, result.status);
    const actorPerson = { id: claim.approverEmployeeId, name: approver.employee_name };

    if (result.outcome === "forwarded") {
      // The next level gets the request; the requester is told it moved up.
      await Promise.all([
        notifyNextLevel(admin, req, result, approver.employee_name, remark),
        notifyRequesterDecision(admin, req, actorPerson, { kind: "forwarded", remark, level: result.level, totalLevels: req.total_levels ?? 1, nextNames: result.next.map((p) => p.name) }, [], "approve-via-email:forwarded"),
      ]);
      return json({
        message: `Approved. The request now goes to level ${result.level} (${result.next.map((p) => p.name).join(", ")}).`,
        requisition: { ...requisition, status: "pending", approvalStage: result.level },
        thread,
        canAct: false,
      });
    }
    // The decision is saved. The mail to the requester, with the other
    // approvers copied, is a second channel and cannot undo it.
    const mail = await notifyRequesterDecision(admin, req, actorPerson, { kind: "approved", remark }, [], "approve-via-email:approve");
    return json({ message: "Request approved.", requisition: { ...requisition, status: "approved" }, thread, canAct: false, requesterNotified: mail.notified, emailError: mail.error });
  }

  if (action === "reject") {
    const reason = typeof payload.reason === "string" ? payload.reason.trim() : "";
    if (!reason) return json({ requisition, thread, canAct: true, error: "Reason is mandatory to reject a request." }, 400);

    const { error: updateError } = await admin.from("requisition")
      .update({ status: "rejected", updated_at: now }).eq("requisition_id", req.requisition_id);
    if (updateError) return json({ error: updateError.message }, 500);

    const { error: insertError } = await admin.from("requisition_rejection").insert({
      requisition_id: req.requisition_id,
      requester_employee_id: req.requester_employee_id,
      rejected_by_employee_id: claim.approverEmployeeId,
      reason: reason.slice(0, 1000),
    });
    if (insertError) return json({ error: insertError.message }, 500);

    const mail = await notifyRequesterDecision(admin, req, { id: claim.approverEmployeeId, name: approver.employee_name }, { kind: "rejected", reason }, [], "approve-via-email:reject");
    return json({ message: "Request rejected.", requisition: { ...requisition, status: "rejected" }, thread, canAct: false, requesterNotified: mail.notified, emailError: mail.error });
  }

  // query — parks a question against the request without deciding it, and
  // emails the requester a reply link. canAct stays true: this same
  // confirmation page is still good for approve/reject/query afterwards.
  const queryMessage = typeof payload.queryMessage === "string" ? payload.queryMessage.trim() : "";
  if (!queryMessage) return json({ requisition, thread, canAct: true, error: "Enter a query or doubt before sending." }, 400);

  const { error: insertError } = await admin.from("requisition_query").insert({
    requisition_id: req.requisition_id,
    message_type: "query",
    message: queryMessage.slice(0, 2000),
    raised_by_employee_id: claim.approverEmployeeId,
  });
  if (insertError) return json({ error: insertError.message }, 500);

  const { data: requesterProfileForMail } = await admin.from("employee_profile")
    .select("email").eq("employee_id", req.requester_employee_id).maybeSingle();
  let mail: { notified: boolean; pending?: boolean; error?: string } = { notified: false, error: "Requester has no email on file." };
  if (requesterProfileForMail?.email) {
    // The query is already saved, so a mail problem must not fail it.
    try {
      const replyToken = await createQueryReplyToken({ requisitionId: req.requisition_id, requesterEmployeeId: req.requester_employee_id });
      // The other approvers are copied.
      const context = await mailContext(admin, req, claim.approverEmployeeId);
      const built = buildQueryEmail(req.form_data ?? {}, requesterProfile?.employee_name ?? "", approver.employee_name, queryMessage, replyToken, context.extra);
      mail = await sendMailBestEffort(requesterProfileForMail.email, built.subject, built.text, built.html, "approve-via-email:query", { cc: context.cc });
    } catch (err) {
      console.error("[approve-via-email:query] could not prepare the email:", err);
      mail = { notified: false, error: String((err as Error)?.message ?? err) };
    }
  }

  return json({
    message: "Query sent to the requester.",
    requisition,
    thread: [...thread, { id: crypto.randomUUID(), type: "query", message: queryMessage, by: approver.employee_name, createdAt: now }],
    canAct: true,
    requesterNotified: mail.notified,
    emailPending: mail.pending,
    emailError: mail.error,
  });
});
