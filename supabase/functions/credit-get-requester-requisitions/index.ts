import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { signAttachments } from "../_shared/credit/attachments.ts";

serveWithCors(async (request) => {
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401); const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, employee_name").eq("auth_user_id", caller.id).maybeSingle(); if (!profile) return json({ error: "Profile not found." }, 404);
  const { data: rows, error } = await admin.from("requisition").select("requisition_id, status, approval_stage, total_levels, form_data, assigned_to_employee_id, created_at").eq("requester_employee_id", profile.employee_id).order("created_at", { ascending: false }); if (error) return json({ error: error.message }, 500);

  // Selling branches this requester was assigned by an Admin — Requisition
  // creation reads this to prefill/offer Branch Code and Branch Name instead
  // of letting the requester type them freely.
  const { data: assignedBranchRows } = await admin.from("requester_selling_branch").select("selling_branch_id").eq("requester_employee_id", profile.employee_id);
  const assignedBranchIds = (assignedBranchRows ?? []).map((row) => row.selling_branch_id);
  const { data: sellingBranches } = assignedBranchIds.length
    ? await admin.from("selling_branches").select("id, name, code").in("id", assignedBranchIds).order("name")
    : { data: [] };
  const ids = [...new Set((rows ?? []).map((row) => row.assigned_to_employee_id))]; const { data: people } = ids.length ? await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", ids) : { data: [] };
  const names = new Map((people ?? []).map((p) => [p.employee_id, p.employee_name]));

  // A Permanent request is with every approver of its current level. So is a
  // Temporary one sent with two approvers.
  const seatedIds = (rows ?? []).map((r) => r.requisition_id);
  const { data: seats } = seatedIds.length
    ? await admin.from("requisition_approver").select("requisition_id, level, approver_employee_id").in("requisition_id", seatedIds)
    : { data: [] };
  const seatIds = [...new Set((seats ?? []).map((s) => s.approver_employee_id))].filter((id) => !names.has(id));
  if (seatIds.length) {
    const { data: seatPeople } = await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", seatIds);
    for (const p of seatPeople ?? []) names.set(p.employee_id, p.employee_name);
  }
  const holders = (row: { requisition_id: string; approval_stage: number | null; assigned_to_employee_id: number }) => {
    const here = (seats ?? []).filter((s) => s.requisition_id === row.requisition_id && s.level === (row.approval_stage ?? 1));
    return here.length ? here.map((s) => names.get(s.approver_employee_id) ?? "—").join(", ") : names.get(row.assigned_to_employee_id) ?? "—";
  };

  // Same "does this need my action" signal as the approver's inbox, mirrored
  // for the requester: last message in the thread being a query (nobody has
  // replied yet) is what should surface the reply box on their dashboard.
  const reqIds = (rows ?? []).map((r) => r.requisition_id);
  const { data: latestQueries } = reqIds.length
    ? await admin.from("requisition_query").select("requisition_id, message_type, created_at").in("requisition_id", reqIds).order("created_at", { ascending: false })
    : { data: [] };
  const latestByRequisition = new Map<string, string>();
  for (const row of latestQueries ?? []) if (!latestByRequisition.has(row.requisition_id)) latestByRequisition.set(row.requisition_id, row.message_type);

  const requestFiles = new Map<string, Awaited<ReturnType<typeof signAttachments>>>();
  for (const r of rows ?? []) if (r.form_data?.attachments?.length) requestFiles.set(r.requisition_id, await signAttachments(admin, r.form_data.attachments));

  return json({ requisitions: (rows ?? []).map((row) => ({ id: row.requisition_id, ...row.form_data, attachments: requestFiles.get(row.requisition_id) ?? [], status: row.status[0].toUpperCase() + row.status.slice(1), approvalStage: row.approval_stage ?? 1, totalLevels: row.total_levels ?? 1, sentAt: row.created_at, requesterName: profile.employee_name, assignedToName: holders(row), awaitingMyReply: latestByRequisition.get(row.requisition_id) === "query" })), sellingBranches: sellingBranches ?? [] });
});
