import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";

// Read-only oversight list for the EDP and Godown roles: every requisition, whoever raised
// it, with its current approver, final decision and conversation size. Nothing
// here writes to the database.
serveWithCors(async (request) => {
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name, is_active").eq("role_id", profile.role_id).maybeSingle();
  if (!role?.is_active || !["EDP", "Godown"].includes(role.role_name)) return json({ error: "Only EDP and Godown users can view this list." }, 403);

  const { data: rows, error } = await admin.from("requisition")
    .select("requisition_id, requester_employee_id, assigned_to_employee_id, status, approval_stage, total_levels, form_data, created_at, updated_at")
    .order("created_at", { ascending: false });
  if (error) return json({ error: error.message }, 500);

  const reqIds = (rows ?? []).map((r) => r.requisition_id);
  const [approvals, rejections, messages, closures] = reqIds.length
    ? await Promise.all([
      admin.from("requisition_approval").select("requisition_id, approved_by_employee_id, approved_at").in("requisition_id", reqIds),
      admin.from("requisition_rejection").select("requisition_id, rejected_by_employee_id, rejected_at").in("requisition_id", reqIds),
      admin.from("requisition_query").select("requisition_id, message_type, created_at").in("requisition_id", reqIds).order("created_at", { ascending: false }),
      admin.from("requisition_closure").select("requisition_id, closed_by_employee_id, closed_at").in("requisition_id", reqIds),
    ])
    : [{ data: [] }, { data: [] }, { data: [] }, { data: [] }];
  const closureBy = new Map((closures.data ?? []).map((c) => [c.requisition_id, { by: c.closed_by_employee_id, at: c.closed_at }]));

  const approvalBy = new Map((approvals.data ?? []).map((a) => [a.requisition_id, { by: a.approved_by_employee_id, at: a.approved_at }]));
  const rejectionBy = new Map((rejections.data ?? []).map((r) => [r.requisition_id, { by: r.rejected_by_employee_id, at: r.rejected_at }]));
  const messageCount = new Map<string, number>();
  const latestMessage = new Map<string, string>();
  for (const row of messages.data ?? []) {
    messageCount.set(row.requisition_id, (messageCount.get(row.requisition_id) ?? 0) + 1);
    if (!latestMessage.has(row.requisition_id)) latestMessage.set(row.requisition_id, row.message_type);
  }

  const peopleIds = [...new Set([
    ...(rows ?? []).flatMap((r) => [r.requester_employee_id, r.assigned_to_employee_id]),
    ...[...approvalBy.values(), ...rejectionBy.values(), ...closureBy.values()].map((d) => d.by),
  ].filter((id) => id !== null && id !== undefined))];
  const { data: people } = peopleIds.length
    ? await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", peopleIds)
    : { data: [] };
  const names = new Map((people ?? []).map((p) => [p.employee_id, p.employee_name]));

  return json({
    requisitions: (rows ?? []).map((r) => {
      const decision = approvalBy.get(r.requisition_id) ?? rejectionBy.get(r.requisition_id) ?? null;
      const form = (r.form_data ?? {}) as Record<string, unknown>;
      const closure = closureBy.get(r.requisition_id) ?? null;
      return {
        id: r.requisition_id,
        dealerName: form.dealerName ?? "",
        dealerCode: form.dealerCode ?? "",
        branchName: form.branchName ?? "",
        branchCode: form.branchCode ?? "",
        tempCreditAmount: form.tempCreditAmount ?? "",
        amountToBeBilled: form.amountToBeBilled ?? "",
        requestType: form.requestType === "Permanent" ? "Permanent" : "Temporary",
        // A closed request shows as Closed. Until then it keeps its own status.
        status: closure ? "Closed" : r.status[0].toUpperCase() + r.status.slice(1),
        closedByName: closure ? names.get(closure.by) ?? "—" : null,
        closedAt: closure?.at ?? null,
        requesterName: names.get(r.requester_employee_id) ?? "—",
        assignedToName: names.get(r.assigned_to_employee_id) ?? "—",
        approvalStage: r.approval_stage ?? 1,
        totalLevels: r.total_levels ?? 1,
        sentAt: r.created_at,
        decisionByName: decision ? names.get(decision.by) ?? "—" : null,
        decisionAt: decision?.at ?? null,
        messageCount: messageCount.get(r.requisition_id) ?? 0,
        awaitingReply: latestMessage.get(r.requisition_id) === "query",
      };
    }),
  });
});
