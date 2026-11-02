// Full query/reply history for one requisition, plus the approval remark or
// rejection reason if it has already been decided — everything the Approver's
// review dialog and the Requester's request detail view need to show what
// was asked, what was answered, and why a decision landed the way it did.
//
// Visibility matches what each dashboard already lists: any active Approver
// can view (get-approver-requisitions shows every pending/referred request to
// every approver, not just the one it is assigned to), and the Requester can
// always view their own.

import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { signAttachments } from "../_shared/credit/attachments.ts";

serveWithCors(async (request) => {
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const { requisitionId } = await request.json();
  if (!requisitionId) return json({ error: "requisitionId is required." }, 400);

  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name").eq("role_id", profile.role_id).maybeSingle();

  const { data: req } = await admin.from("requisition").select("requisition_id, requester_employee_id").eq("requisition_id", requisitionId).maybeSingle();
  if (!req) return json({ error: "Request not found." }, 404);
  const isOwnRequest = req.requester_employee_id === profile.employee_id;
  if (!isOwnRequest && role?.role_name !== "Approver") return json({ error: "You cannot view this request." }, 403);

  const [threadResult, approvalResult, rejectionResult, firstApprovalResult] = await Promise.all([
    admin.from("requisition_query").select("query_id, message_type, message, raised_by_employee_id, created_at, attachments").eq("requisition_id", requisitionId).order("created_at", { ascending: true }),
    admin.from("requisition_approval").select("remark, approved_by_employee_id, approved_at, attachments").eq("requisition_id", requisitionId).maybeSingle(),
    admin.from("requisition_rejection").select("reason, rejected_by_employee_id, rejected_at, attachments").eq("requisition_id", requisitionId).maybeSingle(),
    admin.from("requisition_first_approval").select("level, remark, approved_by_employee_id, approved_at, attachments").eq("requisition_id", requisitionId).order("level"),
  ]);
  if (threadResult.error) return json({ error: threadResult.error.message }, 500);

  const byIds = [...new Set((threadResult.data ?? []).map((row) => row.raised_by_employee_id))];
  for (const a of firstApprovalResult.data ?? []) byIds.push(a.approved_by_employee_id);
  const decisionById = approvalResult.data?.approved_by_employee_id ?? rejectionResult.data?.rejected_by_employee_id;
  if (decisionById) byIds.push(decisionById);
  const { data: people } = byIds.length ? await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", byIds) : { data: [] };
  const names = new Map((people ?? []).map((p) => [p.employee_id, p.employee_name]));

  const thread = await Promise.all((threadResult.data ?? []).map(async (row) => ({
    id: row.query_id,
    type: row.message_type,
    message: row.message,
    by: names.get(row.raised_by_employee_id) ?? "—",
    createdAt: row.created_at,
    attachments: await signAttachments(admin, row.attachments),
  })));

  const earlierApprovals = await Promise.all((firstApprovalResult.data ?? []).map(async (a) => ({ level: a.level, remark: a.remark, by: names.get(a.approved_by_employee_id) ?? "—", at: a.approved_at, attachments: await signAttachments(admin, a.attachments) })));
  return json({
    thread,
    earlierApprovals,
    approval: approvalResult.data ? { remark: approvalResult.data.remark, by: names.get(approvalResult.data.approved_by_employee_id) ?? "—", at: approvalResult.data.approved_at, attachments: await signAttachments(admin, approvalResult.data.attachments) } : null,
    rejection: rejectionResult.data ? { reason: rejectionResult.data.reason, by: names.get(rejectionResult.data.rejected_by_employee_id) ?? "—", at: rejectionResult.data.rejected_at, attachments: await signAttachments(admin, rejectionResult.data.attachments) } : null,
  });
});
