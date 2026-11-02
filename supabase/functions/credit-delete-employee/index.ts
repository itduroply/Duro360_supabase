import { authenticatedUser, serveWithCors, adminClient, isActiveAdmin, json } from "../_shared/credit/auth.ts";
import { permanentApproverInUse } from "../_shared/credit/permanentApprovers.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request);
  if (!caller || !await isActiveAdmin(caller.id)) return json({ error: "Only an active Super Admin can revoke credit approval employees." }, 403);
  const { employeeId } = await request.json() as { employeeId?: number };
  if (!employeeId) return json({ error: "Employee ID is required." }, 400);

  const admin = adminClient();
  const { data: employee } = await admin.from("employee_profile").select("auth_user_id, employee_name, is_active").eq("employee_id", employeeId).maybeSingle();
  if (!employee) return json({ error: "Employee not found." }, 404);
  if (employee.auth_user_id === caller.id) return json({ error: "You cannot revoke your own account." }, 400);
  if (!employee.is_active) return json({ error: "This employee is already inactive." }, 400);

  // An approver cannot be revoked while a request waits on them, or while a
  // routing rule sends requests to them. Either would leave requests stuck
  // with someone who can no longer act.
  const { count: openRequests } = await admin.from("requisition").select("requisition_id", { count: "exact", head: true })
    .eq("assigned_to_employee_id", employeeId).in("status", ["pending", "referred"]);
  if (openRequests) return json({ error: "This approver still has open requests. Move or finish them first." }, 400);
  const { data: usedBy } = await admin.from("requester_approval_rule")
    .select("requester_employee_id").or(`approver_employee_id.eq.${employeeId},second_approver_employee_id.eq.${employeeId}`).eq("is_active", true).limit(1);
  if (usedBy?.length) {
    const { data: requester } = await admin.from("employee_profile").select("employee_name").eq("employee_id", usedBy[0].requester_employee_id).maybeSingle();
    return json({ error: `${requester?.employee_name ?? "A requester"} has a routing rule that sends requests to this approver. Change that rule first.` }, 400);
  }

  // The same for Permanent requests, which are not held by assigned_to alone.
  const inUse = await permanentApproverInUse(admin, employeeId);
  if (inUse) return json({ error: inUse }, 400);

  // Routing rules and requisition history point at this person, so the record
  // stays. Their access to credit approval stops at once.
  const { error } = await admin.from("employee_profile")
    .update({ is_active: false, updated_at: new Date().toISOString() })
    .eq("employee_id", employeeId);
  if (error) return json({ error: error.message }, 400);
  return json({ message: `${employee.employee_name} has been revoked and can no longer act on credit approval.` });
});
