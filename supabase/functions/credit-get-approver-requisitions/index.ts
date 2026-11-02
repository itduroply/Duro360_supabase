import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { signAttachments } from "../_shared/credit/attachments.ts";

serveWithCors(async (request) => {
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, employee_name, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name").eq("role_id", profile.role_id).maybeSingle();
  if (role?.role_name !== "Approver") return json({ error: "Only approvers can view this list." }, 403);

  // Every open request is listed, so an approver can read one assigned to a
  // colleague. canApprove tells the screen which ones this approver may act on.
  const { data: rows, error } = await admin.from("requisition")
    .select("requisition_id, requester_employee_id, assigned_to_employee_id, status, approval_stage, total_levels, form_data, created_at")
    .in("status", ["pending", "referred"]).order("created_at", { ascending: false });
  if (error) return json({ error: error.message }, 500);

  const reqIds = (rows ?? []).map((r) => r.requisition_id);

  // A Permanent request is held by every approver of its current level, and
  // carries the approvals of the levels below it.
  const [seatsResult, earlierResult] = reqIds.length
    ? await Promise.all([
      admin.from("requisition_approver").select("requisition_id, level, approver_employee_id").in("requisition_id", reqIds),
      admin.from("requisition_first_approval").select("requisition_id, level, approved_by_employee_id, remark, approved_at").in("requisition_id", reqIds).order("level"),
    ])
    : [{ data: [] }, { data: [] }];
  const seats = seatsResult.data ?? [];
  const earlier = earlierResult.data ?? [];

  const peopleIds = [...new Set([
    ...(rows ?? []).flatMap((r) => [r.requester_employee_id, r.assigned_to_employee_id]),
    ...seats.map((s) => s.approver_employee_id),
    ...earlier.map((a) => a.approved_by_employee_id),
  ].filter((id) => id !== null && id !== undefined))];
  const { data: people } = peopleIds.length ? await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", peopleIds) : { data: [] };
  const names = new Map((people ?? []).map((p) => [p.employee_id, p.employee_name]));
  const nameList = (ids: number[]) => ids.map((id) => names.get(id) ?? "—").join(", ");

  // The newest message on a request tells whether the ball is still with the
  // requester (the last message is a query nobody has answered). It shows as a
  // small badge so the approver does not have to open every row to find out.
  const { data: latestQueries } = reqIds.length
    ? await admin.from("requisition_query").select("requisition_id, message_type, created_at").in("requisition_id", reqIds).order("created_at", { ascending: false })
    : { data: [] };
  const latestByRequisition = new Map<string, string>();
  for (const row of latestQueries ?? []) if (!latestByRequisition.has(row.requisition_id)) latestByRequisition.set(row.requisition_id, row.message_type);

  const requestFiles = new Map<string, Awaited<ReturnType<typeof signAttachments>>>();
  for (const r of rows ?? []) if (r.form_data?.attachments?.length) requestFiles.set(r.requisition_id, await signAttachments(admin, r.form_data.attachments));

  return json({
    requisitions: (rows ?? []).map((r) => {
      const stage = r.approval_stage ?? 1;
      const permanent = r.form_data?.requestType === "Permanent";
      const mine = seats.filter((s) => s.requisition_id === r.requisition_id);
      const here = mine.filter((s) => s.level === stage).map((s) => s.approver_employee_id);
      const above = mine.filter((s) => s.level === stage + 1).map((s) => s.approver_employee_id);
      return {
        id: r.requisition_id,
        ...r.form_data,
        attachments: requestFiles.get(r.requisition_id) ?? [],
        status: r.status,
        approvalStage: stage,
        totalLevels: r.total_levels ?? 1,
        nextLevelNames: above.length ? nameList(above) : null,
        earlierApprovals: earlier
          .filter((a) => a.requisition_id === r.requisition_id)
          .map((a) => ({ level: a.level, byName: names.get(a.approved_by_employee_id) ?? "—", remark: a.remark, at: a.approved_at })),
        sentAt: r.created_at,
        requesterName: names.get(r.requester_employee_id) ?? "—",
        assignedToName: here.length ? nameList(here) : names.get(r.assigned_to_employee_id) ?? "—",
        canApprove: permanent ? here.includes(profile.employee_id) : r.assigned_to_employee_id === profile.employee_id || here.includes(profile.employee_id),
        awaitingRequesterReply: latestByRequisition.get(r.requisition_id) === "query",
        requesterReplied: latestByRequisition.get(r.requisition_id) === "reply",
      };
    }),
  });
});
