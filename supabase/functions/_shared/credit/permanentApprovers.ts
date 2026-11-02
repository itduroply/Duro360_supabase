// The approval levels of a Permanent request, and who may act at each one.
// Amounts play no part. Temporary requests do not use any of this.
//
// deno-lint-ignore no-explicit-any
type Admin = any;

export type Level = { level: number; approverIds: number[] };

// The current setup, as levels in order. Reads credit_permanent_approver.
export async function loadLevels(admin: Admin): Promise<Level[]> {
  const { data, error } = await admin.from("credit_permanent_approver")
    .select("level, approver_employee_id").eq("is_active", true).order("level");
  if (error) throw new Error(`credit_permanent_approver: ${error.message}`);
  const byLevel = new Map<number, number[]>();
  for (const row of (data ?? []) as { level: number; approver_employee_id: number }[]) {
    byLevel.set(row.level, [...(byLevel.get(row.level) ?? []), row.approver_employee_id]);
  }
  return [...byLevel].sort((a, b) => a[0] - b[0]).map(([level, approverIds]) => ({ level, approverIds }));
}

// Levels must run 1, 2, 3 with no gap, every level needs a person, and nobody
// may sit at two levels (one person could otherwise approve every step).
// All must be active Approver users. Returns a message, or null when fine.
export async function checkLevels(admin: Admin, levels: Level[]) {
  if (levels.length === 0) return "No approval levels are set.";
  if (levels.some((l, i) => l.level !== i + 1)) return "Levels must run 1, 2, 3 with no gap.";
  if (levels.some((l) => l.approverIds.length === 0)) return "Every level needs at least one approver.";
  const all = levels.flatMap((l) => l.approverIds);
  if (new Set(all).size !== all.length) return "A person cannot be at more than one level, or twice at the same level.";

  const [{ data: people }, { data: role }] = await Promise.all([
    admin.from("employee_profile").select("employee_id, role_id, is_active").in("employee_id", all),
    admin.from("mst_role").select("role_id, is_active").eq("role_name", "Approver").maybeSingle(),
  ]);
  if (!role?.is_active || people?.length !== all.length ||
      people.some((p: { is_active: boolean; role_id: number }) => !p.is_active || p.role_id !== role.role_id)) {
    return "Every approver must be an active Approver user.";
  }
  return null;
}

// Copies the levels onto a request, so a later change does not reach it.
export async function snapshotLevels(admin: Admin, requisitionId: string, levels: Level[]) {
  const rows = levels.flatMap((l) => l.approverIds.map((id) => ({ requisition_id: requisitionId, level: l.level, approver_employee_id: id })));
  const { error } = await admin.from("requisition_approver").insert(rows);
  return error?.message ?? null;
}

export type Person = { id: number; name: string; email: string | null };

// The people who can act on a request right now. Permanent: the approvers of
// its current level, still active. Temporary: the one assigned approver.
export async function currentApprovers(
  admin: Admin,
  req: { requisition_id: string; assigned_to_employee_id: number; approval_stage: number | null; form_data: Record<string, unknown> | null },
): Promise<Person[]> {
  // Permanent requests, and Temporary ones sent with two approvers, keep their
  // approvers in requisition_approver. Other Temporary requests have one.
  let ids: number[] = [req.assigned_to_employee_id];
  const { data } = await admin.from("requisition_approver").select("approver_employee_id")
    .eq("requisition_id", req.requisition_id).eq("level", req.approval_stage ?? 1);
  if (data?.length || req.form_data?.requestType === "Permanent") {
    ids = (data ?? []).map((r: { approver_employee_id: number }) => r.approver_employee_id);
  }
  if (ids.length === 0) return [];
  const { data: people } = await admin.from("employee_profile")
    .select("employee_id, employee_name, email, is_active").in("employee_id", ids);
  return (people ?? [])
    .filter((p: { is_active: boolean }) => p.is_active)
    .map((p: { employee_id: number; employee_name: string; email: string | null }) => ({ id: p.employee_id, name: p.employee_name, email: p.email }));
}

// May this person approve, reject or query this request now?
export async function canActOn(
  admin: Admin,
  req: { requisition_id: string; assigned_to_employee_id: number; approval_stage: number | null; form_data: Record<string, unknown> | null },
  employeeId: number,
) {
  if (req.form_data?.requestType !== "Permanent" && req.assigned_to_employee_id === employeeId) return true;
  const { data } = await admin.from("requisition_approver").select("approver_employee_id")
    .eq("requisition_id", req.requisition_id).eq("level", req.approval_stage ?? 1).eq("approver_employee_id", employeeId).maybeSingle();
  return Boolean(data);
}

// Why this person cannot be revoked or moved off the Approver role, or null.
// Covers Permanent requests: waiting on them at their level, or they are still
// named in the current approval levels.
export async function permanentApproverInUse(admin: Admin, employeeId: number) {
  const { data: setup } = await admin.from("credit_permanent_approver")
    .select("id").eq("approver_employee_id", employeeId).eq("is_active", true).limit(1);
  if (setup?.length) return "This person is an approver in the Permanent approval levels. Remove them there first.";

  const { data: seats } = await admin.from("requisition_approver")
    .select("requisition_id, level").eq("approver_employee_id", employeeId);
  const ids = [...new Set((seats ?? []).map((s: { requisition_id: string }) => s.requisition_id))];
  if (ids.length === 0) return null;
  const { data: open } = await admin.from("requisition")
    .select("requisition_id, approval_stage").in("requisition_id", ids).in("status", ["pending", "referred"]);
  const waiting = (open ?? []).some((r: { requisition_id: string; approval_stage: number }) =>
    (seats ?? []).some((s: { requisition_id: string; level: number }) => s.requisition_id === r.requisition_id && s.level === r.approval_stage));
  return waiting ? "A Permanent request is waiting on this approver. Finish it or move it first." : null;
}
