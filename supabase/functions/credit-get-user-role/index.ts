import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";

serveWithCors(async (request) => {
  const user = await authenticatedUser(request);
  if (!user) return json({ error: "Unauthorized" }, 401);

  // authenticatedUser() returns this portal's own user id, which is what
  // employee_profile.auth_user_id holds, so a plain lookup is enough.
  const admin = adminClient();
  const { data: employee, error } = await admin
    .from("employee_profile")
    .select("employee_name, role_id, is_active")
    .eq("auth_user_id", user.id)
    .maybeSingle();
  if (error || !employee?.is_active) return json({ error: "Active employee profile not found." }, 403);

  const { data: role } = await admin
    .from("mst_role")
    .select("role_name, is_active")
    .eq("role_id", employee.role_id)
    .maybeSingle();
  if (!role?.is_active) return json({ error: "Active role not found." }, 403);
  return json({ name: employee.employee_name, role: role.role_name.toLowerCase() });
});
