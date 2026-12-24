import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { signAttachments } from "../_shared/credit/attachments.ts";

// Full read-only timeline of one requisition for the EDP role: when it was
// sent, the query/reply conversation and the final decision,
// merged into one list ordered by time. Nothing here writes to the database.
serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name, is_active").eq("role_id", profile.role_id).maybeSingle();
  if (!role?.is_active || !["EDP", "Godown"].includes(role.role_name)) return json({ error: "Only EDP and Godown users can view this conversation." }, 403);

  const { requisitionId } = await request.json() as { requisitionId?: string };
  if (!requisitionId) return json({ error: "requisitionId is required." }, 400);

  const { data: req } = await admin.from("requisition")
    .select("requisition_id, requester_employee_id, assigned_to_employee_id, status, approval_stage, total_levels, form_data, created_at")
    .eq("requisition_id", requisitionId).maybeSingle();
  if (!req) return json({ error: "Request not found." }, 404);

  const [threadResult, approvalResult, rejectionResult, firstApprovalResult, closureResult] = await Promise.all([
    admin.from("requisition_query").select("query_id, message_type, message, raised_by_employee_id, created_at, attachments").eq("requisition_id", requisitionId).order("created_at", { ascending: true }),
    admin.from("requisition_approval").select("remark, approved_by_employee_id, approved_at, attachments").eq("requisition_id", requisitionId).maybeSingle(),
    admin.from("requisition_rejection").select("reason, rejected_by_employee_id, rejected_at, attachments").eq("requisition_id", requisitionId).maybeSingle(),
    admin.from("requisition_first_approval").select("level, remark, approved_by_employee_id, approved_at, attachments").eq("requisition_id", requisitionId).order("level"),
    admin.from("requisition_closure").select("remark, closed_by_employee_id, closed_at").eq("requisition_id", requisitionId).maybeSingle(),
  ]);
  if (threadResult.error) return json({ error: threadResult.error.message }, 500);

  // Once a Permanent request has moved on, assigned_to is the Final Approver,
  // and the person it was first sent to is the one who gave the first approval.
  const earlierApprovals = firstApprovalResult.data ?? [];
  const firstApproverId = earlierApprovals[0]?.approved_by_employee_id ?? req.assigned_to_employee_id;
  const ids = new Set<number>([req.requester_employee_id, req.assigned_to_employee_id, firstApproverId]);
  for (const row of threadResult.data ?? []) ids.add(row.raised_by_employee_id);
  for (const a of earlierApprovals) ids.add(a.approved_by_employee_id);
  if (approvalResult.data) ids.add(approvalResult.data.approved_by_employee_id);
  if (rejectionResult.data) ids.add(rejectionResult.data.rejected_by_employee_id);
  if (closureResult.data) ids.add(closureResult.data.closed_by_employee_id);
  const idList = [...ids].filter((id) => id !== null && id !== undefined);
  const { data: people } = idList.length
    ? await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", idList)
    : { data: [] };
  const names = new Map((people ?? []).map((p) => [p.employee_id, p.employee_name]));
  const nameOf = (id: number | null | undefined) => (id === null || id === undefined ? "—" : names.get(id) ?? "—");

  const signed = new Map<string | number, Awaited<ReturnType<typeof signAttachments>>>();
  for (const m of threadResult.data ?? []) signed.set(m.query_id, await signAttachments(admin, m.attachments));

  type Event = { attachments?: Awaited<ReturnType<typeof signAttachments>>; id: string; kind: "sent" | "query" | "reply" | "firstApproved" | "approved" | "rejected" | "closed"; at: string; by: string; to?: string; text?: string | null; side: "requester" | "approver" };
  const events: Event[] = [
    { id: "sent", kind: "sent", at: req.created_at, by: nameOf(req.requester_employee_id), to: nameOf(firstApproverId), side: "requester" },
    ...(threadResult.data ?? []).map((m): Event => ({ id: `msg-${m.query_id}`, kind: m.message_type === "reply" ? "reply" : "query", at: m.created_at, by: nameOf(m.raised_by_employee_id), text: m.message, attachments: signed.get(m.query_id), side: m.message_type === "reply" ? "requester" : "approver" })),
  ];
  for (const a of earlierApprovals) events.push({ id: `level-${a.level}`, kind: "firstApproved", at: a.approved_at, by: nameOf(a.approved_by_employee_id), text: `Level ${a.level} approved${a.remark ? `: ${a.remark}` : ""}`, side: "approver", attachments: await signAttachments(admin, a.attachments) });
  if (approvalResult.data) events.push({ id: "approved", kind: "approved", at: approvalResult.data.approved_at, by: nameOf(approvalResult.data.approved_by_employee_id), text: approvalResult.data.remark, side: "approver", attachments: await signAttachments(admin, approvalResult.data.attachments) });
  if (rejectionResult.data) events.push({ id: "rejected", kind: "rejected", at: rejectionResult.data.rejected_at, by: nameOf(rejectionResult.data.rejected_by_employee_id), text: rejectionResult.data.reason, side: "approver", attachments: await signAttachments(admin, rejectionResult.data.attachments) });
  if (closureResult.data) events.push({ id: "closed", kind: "closed", at: closureResult.data.closed_at, by: nameOf(closureResult.data.closed_by_employee_id), text: closureResult.data.remark, side: "approver" });
  events.sort((a, b) => new Date(a.at).getTime() - new Date(b.at).getTime());

  const form = (req.form_data ?? {}) as Record<string, unknown>;
  return json({
    requisition: {
      // Everything the Requester entered, same as the Approver sees it.
      ...form,
      id: req.requisition_id,
      requestType: form.requestType === "Permanent" ? "Permanent" : "Temporary",
      status: closureResult.data ? "Closed" : req.status[0].toUpperCase() + req.status.slice(1),
      sentAt: req.created_at,
      requesterName: nameOf(req.requester_employee_id),
      assignedToName: nameOf(req.assigned_to_employee_id),
      approvalStage: req.approval_stage ?? 1,
      totalLevels: req.total_levels ?? 1,
      earlierApprovals: earlierApprovals.map((a) => ({ level: a.level, byName: nameOf(a.approved_by_employee_id), remark: a.remark, at: a.approved_at })),
      // The last Approver. Set only once the request is approved.
      approvedByName: approvalResult.data ? nameOf(approvalResult.data.approved_by_employee_id) : null,
      approvedAt: approvalResult.data?.approved_at ?? null,
      approvalRemark: approvalResult.data?.remark ?? null,
      // Only an approved request that is not closed yet can be closed.
      canClose: req.status === "approved" && !closureResult.data,
      closedByName: closureResult.data ? nameOf(closureResult.data.closed_by_employee_id) : null,
      closedAt: closureResult.data?.closed_at ?? null,
    },
    events,
  });
});
