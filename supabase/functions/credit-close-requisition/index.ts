import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";

// EDP closes a request after the last Approver approved it. The closure is a
// separate record. The requisition itself is not changed.
serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();
  const { data: profile } = await admin.from("employee_profile").select("employee_id, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);
  const { data: role } = await admin.from("mst_role").select("role_name, is_active").eq("role_id", profile.role_id).maybeSingle();
  if (!role?.is_active || role.role_name !== "EDP") return json({ error: "Only EDP users can close a request." }, 403);

  const { requisitionId, remark } = await request.json() as { requisitionId?: string; remark?: string };
  if (!requisitionId) return json({ error: "requisitionId is required." }, 400);

  // The remark is optional. The column is NOT NULL, so no remark is stored as "".
  const cleanRemark = typeof remark === "string" ? remark.trim() : "";

  const { data: req } = await admin.from("requisition").select("requisition_id, status").eq("requisition_id", requisitionId).maybeSingle();
  if (!req) return json({ error: "Request not found." }, 404);
  if (req.status !== "approved") return json({ error: "Only an approved request can be closed." }, 409);

  const { error } = await admin.from("requisition_closure").insert({
    requisition_id: requisitionId,
    closed_by_employee_id: profile.employee_id,
    remark: cleanRemark.slice(0, 1000),
  });
  // The primary key makes a second close fail, so two EDP users cannot both close it.
  if (error?.code === "23505") return json({ error: "This request is already closed." }, 409);
  if (error) return json({ error: error.message }, 500);
  return json({ message: "Request closed." });
});
