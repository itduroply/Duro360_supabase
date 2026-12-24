import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { signAttachments } from "../_shared/credit/attachments.ts";

serveWithCors(async (request) => {
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, role_id").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name").eq("role_id", profile.role_id).maybeSingle();
  if (role?.role_name !== "Approver") return json({ error: "Only approvers can view this history." }, 403);

  // Two audit tables, one timeline: what this approver approved and what they rejected.
  // A first approval of a Permanent request is a third kind: it passed the
  // request on, so it shows as Forwarded and does not count as the decision.
  const [approvalsResult, rejectionsResult, forwardedResult] = await Promise.all([
    admin.from("requisition_approval").select("requisition_id, requester_employee_id, approved_at, remark").eq("approved_by_employee_id", profile.employee_id).order("approved_at", { ascending: false }),
    admin.from("requisition_rejection").select("requisition_id, requester_employee_id, rejected_at, reason").eq("rejected_by_employee_id", profile.employee_id).order("rejected_at", { ascending: false }),
    admin.from("requisition_first_approval").select("requisition_id, requester_employee_id, approved_at, remark").eq("approved_by_employee_id", profile.employee_id).order("approved_at", { ascending: false }),
  ]);
  if (approvalsResult.error || rejectionsResult.error || forwardedResult.error) return json({ error: "Could not load action history." }, 500);

  const actions = [
    ...(forwardedResult.data ?? []).map((r) => ({ requisitionId: r.requisition_id, requesterId: r.requester_employee_id, action: "Forwarded", actionAt: r.approved_at, reason: r.remark })),
    ...(approvalsResult.data ?? []).map((r) => ({ requisitionId: r.requisition_id, requesterId: r.requester_employee_id, action: "Approved", actionAt: r.approved_at, reason: r.remark })),
    ...(rejectionsResult.data ?? []).map((r) => ({ requisitionId: r.requisition_id, requesterId: r.requester_employee_id, action: "Rejected", actionAt: r.rejected_at, reason: r.reason })),
  ].sort((a, b) => b.actionAt.localeCompare(a.actionAt));

  const reqIds = [...new Set(actions.map((a) => a.requisitionId))];
  const employeeIds = [...new Set(actions.map((a) => a.requesterId))];
  // The full request goes with each row, so a decided request opens in the
  // same read-only window as a pending one.
  const { data: requisitions } = reqIds.length ? await admin.from("requisition").select("requisition_id, form_data, status, approval_stage, total_levels, created_at").in("requisition_id", reqIds) : { data: [] };
  const { data: employees } = employeeIds.length ? await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", employeeIds) : { data: [] };
  const forms = new Map((requisitions ?? []).map((r) => [r.requisition_id, r.form_data]));
  const reqRows = new Map((requisitions ?? []).map((r) => [r.requisition_id, r]));
  const files = new Map<string, Awaited<ReturnType<typeof signAttachments>>>();
  for (const r of requisitions ?? []) if (r.form_data?.attachments?.length) files.set(r.requisition_id, await signAttachments(admin, r.form_data.attachments));
  const cap = (s: unknown) => (typeof s === "string" && s ? s[0].toUpperCase() + s.slice(1) : s);
  const names = new Map((employees ?? []).map((e) => [e.employee_id, e.employee_name]));

  return json({
    actions: actions.map((a) => ({
      id: `${a.action}-${a.requisitionId}`,
      action: a.action,
      actionAt: a.actionAt,
      reason: a.reason,
      requesterName: names.get(a.requesterId) ?? "—",
      ...(forms.get(a.requisitionId) ?? {}),
      requisitionId: a.requisitionId,
      attachments: files.get(a.requisitionId) ?? [],
      status: cap(reqRows.get(a.requisitionId)?.status) ?? null,
      approvalStage: reqRows.get(a.requisitionId)?.approval_stage ?? 1,
      totalLevels: reqRows.get(a.requisitionId)?.total_levels ?? 1,
      sentAt: reqRows.get(a.requisitionId)?.created_at ?? null,
    })),
  });
});
