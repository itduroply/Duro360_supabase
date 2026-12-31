import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { creditProfile } from "../_shared/credit/roles.ts";

// The caller's credit roles. `role` is the main role (as before); `roles` lists
// every active role, main first, including extra roles (employee_profile.extra_role_ids).
serveWithCors(async (request) => {
  const user = await authenticatedUser(request);
  if (!user) return json({ error: "Unauthorized" }, 401);

  // authenticatedUser() returns this portal's own user id, which is what
  // employee_profile.auth_user_id holds.
  const profile = await creditProfile(adminClient(), user.id);
  if (!profile?.is_active) return json({ error: "Active employee profile not found." }, 403);
  if (!profile.roles.length) return json({ error: "Active role not found." }, 403);

  const roles = profile.roles.map((r) => r.toLowerCase());
  return json({ name: profile.employee_name, role: roles[0], roles });
});
