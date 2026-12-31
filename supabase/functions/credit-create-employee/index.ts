// Adds a person to credit approval as a Requester, Approver or EDP.
//
// The person must already have a portal login (a profiles row). The credit
// record points at that login, so nobody gets a second password. If this
// email or employee code belongs to a revoked employee, that record is turned
// back on instead of adding a second one.

import { authenticatedUser, serveWithCors, adminClient, isActiveAdmin, json } from "../_shared/credit/auth.ts";
import {
  type ApprovalRule, type NormalizedRule, checkRequesterSetup, normalizeRules, saveRequesterSetup,
} from "../_shared/credit/employee.ts";
import { extraRoleIdsFor } from "../_shared/credit/roles.ts";

type CreateEmployeeBody = {
  email?: string;
  employeeCode?: string;
  employeeName?: string;
  mobileNo?: string;
  roleName?: "Requester" | "Approver" | "EDP" | "Godown";
  departmentId?: number | null;
  designationId?: number | null;
  branchId?: string | null;
  approvalRules?: ApprovalRule[];
  sellingBranchIds?: number[];
  // Extra roles on top of roleName, e.g. ["EDP"].
  extraRoleNames?: string[];
};

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();

  if (!await isActiveAdmin(caller.id)) {
    return json({ error: "Only an active Super Admin can add credit approval employees." }, 403);
  }

  const body = await request.json() as CreateEmployeeBody;
  const email = body.email?.trim().toLowerCase();
  if (!email || !/^\S+@\S+\.\S+$/.test(email) ||
      !body.employeeCode?.trim() || !body.employeeName?.trim() || !body.roleName) {
    return json({ error: "Email, employee code, name, and role are required." }, 400);
  }
  const sellingBranchIds = Array.isArray(body.sellingBranchIds)
    ? [...new Set(body.sellingBranchIds.map(Number).filter(Number.isInteger))]
    : [];
  if (body.roleName === "Requester" && sellingBranchIds.length === 0) {
    return json({ error: "Assign at least one Selling Branch for a Requester." }, 400);
  }

  const { data: role } = await admin.from("mst_role")
    .select("role_id, is_active").eq("role_name", body.roleName).maybeSingle();
  if (!role?.is_active) return json({ error: "Selected role is inactive or invalid." }, 400);
  const extraRoleIds = await extraRoleIdsFor(admin, body.extraRoleNames, role.role_id);
  if (typeof extraRoleIds === "string") return json({ error: extraRoleIds }, 400);

  // If this email or employee code already belongs to a revoked employee,
  // that record is reused instead of inserting a duplicate.
  const trimmedCode = body.employeeCode.trim();
  const [{ data: profileByEmail }, { data: profileByCode }] = await Promise.all([
    admin.from("employee_profile").select("employee_id, auth_user_id, is_active, employee_code, employee_name, email").eq("email", email).maybeSingle(),
    admin.from("employee_profile").select("employee_id, auth_user_id, is_active, employee_code, employee_name, email").eq("employee_code", trimmedCode).maybeSingle(),
  ]);
  // Two active employees sharing an email or an Employee ID would make
  // approval routing ambiguous, so both clashes are refused. The message names
  // who holds it: the usual cause is that the person is already on the system.
  if (profileByEmail?.is_active) {
    return json({ error: `This email already belongs to ${profileByEmail.employee_name} (${profileByEmail.employee_code}), who is active. Edit that employee instead of adding them again.` }, 400);
  }
  if (profileByCode?.is_active) {
    const sameEmail = profileByCode.email?.trim().toLowerCase() === email;
    return json({
      error: sameEmail
        ? `${profileByCode.employee_name} is already active on the system as ${profileByCode.employee_code}. Edit that employee to change their role or details.`
        : `Employee ID ${profileByCode.employee_code} is already assigned to ${profileByCode.employee_name} (${profileByCode.email}), who is active. Use this employee's own ID instead.`,
    }, 400);
  }
  if (profileByCode && profileByEmail && profileByCode.employee_id !== profileByEmail.employee_id) {
    return json({ error: "This email and Employee ID belong to two different revoked profiles. Use a matching pair, or pick a different Employee ID." }, 400);
  }
  const existingProfile = profileByEmail ?? profileByCode ?? null;

  // The person's portal login. The email must match exactly one active login.
  const { data: logins, error: loginError } = await admin.from("profiles").select("id, status").eq("email", email);
  if (loginError) return json({ error: loginError.message }, 500);
  if (!logins || logins.length === 0) {
    return json({ error: "This person has no portal login yet. Create their login in Users first, then add them here." }, 400);
  }
  if (logins.length > 1) {
    return json({ error: "More than one portal login uses this email. Confirm which person this is before adding them here." }, 409);
  }
  if (logins[0].status !== "ACTIVE") {
    return json({ error: "This person's portal login is inactive. Activate it in Users first." }, 400);
  }
  const authUserId = existingProfile?.auth_user_id ?? logins[0].id as string;

  // Check everything before writing anything.
  let rules: NormalizedRule[] = [];
  if (body.roleName === "Requester") {
    try { rules = normalizeRules(body.approvalRules); } catch (error) {
      return json({ error: error instanceof Error ? error.message : "Invalid approval rules." }, 400);
    }
    const problem = await checkRequesterSetup(admin, rules, sellingBranchIds);
    if (problem) return json({ error: problem }, 400);
  }

  const profilePayload = {
    employee_code: trimmedCode,
    employee_name: body.employeeName.trim(),
    email,
    mobile_no: body.mobileNo?.trim() || null,
    role_id: role.role_id,
    department_id: body.departmentId ?? null,
    designation_id: body.designationId ?? null,
    branch_code: body.branchId ?? null,
    extra_role_ids: extraRoleIds,
    is_active: true,
  };

  let employeeId: number;
  if (existingProfile) {
    const { error: profileError } = await admin.from("employee_profile")
      .update(profilePayload).eq("employee_id", existingProfile.employee_id);
    if (profileError) return json({ error: profileError.message }, 400);
    employeeId = existingProfile.employee_id;
  } else {
    const { data: profile, error: profileError } = await admin.from("employee_profile")
      .insert({ ...profilePayload, auth_user_id: authUserId }).select("employee_id").single();
    if (profileError) return json({ error: profileError.message }, 400);
    employeeId = profile.employee_id;
  }

  // Rules, rule dealers and branches. If this fails, undo the employee too.
  const setupError = await saveRequesterSetup(admin, employeeId, rules, body.roleName === "Requester" ? sellingBranchIds : []);
  if (setupError) {
    await saveRequesterSetup(admin, employeeId, [], []);
    if (existingProfile) await admin.from("employee_profile").update({ is_active: false }).eq("employee_id", employeeId);
    else await admin.from("employee_profile").delete().eq("employee_id", employeeId);
    return json({ error: setupError }, 400);
  }

  return json({ employeeId, userId: authUserId, message: "Employee added successfully." }, 201);
});
