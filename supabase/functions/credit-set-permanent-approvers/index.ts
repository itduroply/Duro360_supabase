// Saves the approval levels of Permanent requests: which Approvers sit at
// Level 1, Level 2 and so on. Super Admin only.
//
// A request keeps the approvers it was sent with, so this changes only requests
// sent after it. A person who is still holding a request at their level can be
// removed from the setup: they keep access to that one request.

import { authenticatedUser, serveWithCors, adminClient, isActiveAdmin, json } from "../_shared/credit/auth.ts";
import { type Level, checkLevels } from "../_shared/credit/permanentApprovers.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request);
  if (!caller || !await isActiveAdmin(caller.id)) return json({ error: "Only an active Super Admin can set the Permanent approvers." }, 403);

  const body = await request.json() as { levels?: { approverIds?: unknown[] }[] };
  if (!Array.isArray(body.levels)) return json({ error: "Levels are required." }, 400);

  // The order sent is the order of the levels: first is Level 1.
  const levels: Level[] = body.levels.map((l, i) => ({
    level: i + 1,
    approverIds: (Array.isArray(l.approverIds) ? l.approverIds : []).map(Number).filter(Number.isInteger),
  }));

  const admin = adminClient();
  const problem = await checkLevels(admin, levels);
  if (problem) return json({ error: problem }, 400);

  // Switch off what is there, then add the new setup. If the add fails, put the
  // old rows back on.
  const { data: previous, error: readError } = await admin.from("credit_permanent_approver").select("id").eq("is_active", true);
  if (readError) return json({ error: readError.message }, 500);
  const previousIds = (previous ?? []).map((r) => r.id);

  if (previousIds.length) {
    const { error } = await admin.from("credit_permanent_approver").update({ is_active: false }).in("id", previousIds);
    if (error) return json({ error: error.message }, 500);
  }
  const { error: insertError } = await admin.from("credit_permanent_approver").insert(
    levels.flatMap((l) => l.approverIds.map((id) => ({ level: l.level, approver_employee_id: id, is_active: true }))),
  );
  if (insertError) {
    if (previousIds.length) await admin.from("credit_permanent_approver").update({ is_active: true }).in("id", previousIds);
    return json({ error: insertError.message }, 500);
  }
  return json({ message: "Permanent approvers saved." });
});
