// The portal logins that can be added to credit approval: active Admin and
// Super Admin logins that are not already an active credit approval employee.
// Logins made from the HR sheet upload (they carry an employee ID) are listed
// too; the picker searches by name, email or employee code.
//
// The Credit Users screen lets a Super Admin pick a person from this list
// instead of typing a name and email, so the email always matches the login.

import { authenticatedUser, serveWithCors, adminClient, isActiveAdmin, json } from "../_shared/credit/auth.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request);
  if (!caller || !await isActiveAdmin(caller.id)) {
    return json({ error: "Only an active Super Admin can list portal logins." }, 403);
  }

  const admin = adminClient();

  // The API returns at most 1000 rows per request, so read page by page.
  const PAGE_SIZE = 1000;
  const logins: { id: string; name: string; email: string; mobile_number: string | null; employee_id: string | null; role: string; selling_branch_id: number | null }[] = [];
  for (let from = 0; ; from += PAGE_SIZE) {
    const { data, error } = await admin.from("profiles")
      .select("id, name, email, mobile_number, employee_id, role, selling_branch_id")
      .in("role", ["ADMIN", "SUPERADMIN"]).eq("status", "ACTIVE")
      .order("name").order("id").range(from, from + PAGE_SIZE - 1);
    if (error) return json({ error: error.message }, 500);
    logins.push(...(data ?? []));
    if (!data || data.length < PAGE_SIZE) break;
  }

  const { data: taken, error: takenError } = await admin.from("employee_profile").select("auth_user_id").eq("is_active", true);
  if (takenError) return json({ error: takenError.message }, 500);
  const alreadyIn = new Set((taken ?? []).map((row) => row.auth_user_id));

  return json({
    logins: logins
      .filter((login) => login.email && !alreadyIn.has(login.id))
      .map((login) => ({
        id: login.id,
        name: login.name,
        email: login.email,
        mobile: login.mobile_number,
        employeeCode: login.employee_id,
        role: login.role,
        sellingBranchId: login.selling_branch_id,
      })),
  });
});
