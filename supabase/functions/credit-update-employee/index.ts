// Changes a credit approval employee: name, mobile, role, branch, and for a
// Requester the selling branches and routing rules.
//
// The login (email and password) lives in the portal, not here, so this
// function never touches it. The email stays as it is.

import { authenticatedUser, serveWithCors, adminClient, isActiveAdmin, json } from "../_shared/credit/auth.ts";
import { permanentApproverInUse } from "../_shared/credit/permanentApprovers.ts";
import { extraRoleIdsFor } from "../_shared/credit/roles.ts";
import {
  type ApprovalRule, type NormalizedRule, checkRequesterSetup, normalizeRules, restoreRequesterSetup,
  saveRequesterSetup, snapshotRequesterSetup,
} from "../_shared/credit/employee.ts";

type UpdateEmployeeBody = {
  employeeId?: number;
  employeeCode?: string;
  employeeName?: string;
  mobileNo?: string;
  roleName?: "Requester" | "Approver" | "EDP" | "Godown";
  departmentId?: number | null;
  designationId?: number | null;
  branchId?: string | null;
  approvalRules?: ApprovalRule[];
  sellingBranchIds?: number[];
  // Extra roles on top of roleName, e.g. ["EDP"]. Left out = keep what is there.
  extraRoleNames?: string[];
};

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request);
  if (!caller || !await isActiveAdmin(caller.id)) {
    return json({ error: "Only an active Super Admin can update credit approval employees." }, 403);
  }

  const body = await request.json() as UpdateEmployeeBody;
  if (!body.employeeId || !body.employeeCode?.trim() || !body.employeeName?.trim() || !body.roleName) {
    return json({ error: "Employee, employee code, name and role are required." }, 400);
  }
  const sellingBranchIds = Array.isArray(body.sellingBranchIds)
    ? [...new Set(body.sellingBranchIds.map(Number).filter(Number.isInteger))]
    : [];
  if (body.roleName === "Requester" && sellingBranchIds.length === 0) {
    return json({ error: "Assign at least one Selling Branch for a Requester." }, 400);
  }

  const admin = adminClient();
  const [{ data: employee }, { data: role }] = await Promise.all([
    admin.from("employee_profile").select("*").eq("employee_id", body.employeeId).maybeSingle(),
    admin.from("mst_role").select("role_id, is_active").eq("role_name", body.roleName).maybeSingle(),
  ]);
  if (!employee) return json({ error: "Employee not found." }, 404);
  if (!role?.is_active) return json({ error: "Selected role is inactive or invalid." }, 400);

  // An employee code belongs to one person.
  const code = body.employeeCode.trim();
  const { data: sameCode } = await admin.from("employee_profile")
    .select("employee_id, employee_name").eq("employee_code", code).neq("employee_id", body.employeeId).maybeSingle();
  if (sameCode) return json({ error: `Employee ID ${code} is already assigned to ${sameCode.employee_name}.` }, 400);

  // Check everything before writing anything.
  let extraRoleIds: number[] | undefined;
  if (body.extraRoleNames !== undefined) {
    const result = await extraRoleIdsFor(admin, body.extraRoleNames, role.role_id);
    if (typeof result === "string") return json({ error: result }, 400);
    extraRoleIds = result;
  }
  let rules: NormalizedRule[] = [];
  if (body.roleName === "Requester") {
    try { rules = normalizeRules(body.approvalRules); } catch (error) {
      return json({ error: error instanceof Error ? error.message : "Invalid approval rules." }, 400);
    }
    const problem = await checkRequesterSetup(admin, rules, sellingBranchIds);
    if (problem) return json({ error: problem }, 400);
  }

  // An approver who still holds open requests must stay an approver.
  if (body.roleName !== "Approver") {
    const { data: approverRole } = await admin.from("mst_role").select("role_id").eq("role_name", "Approver").maybeSingle();
    if (approverRole && employee.role_id === approverRole.role_id) {
      const { count } = await admin.from("requisition").select("requisition_id", { count: "exact", head: true })
        .eq("assigned_to_employee_id", body.employeeId).in("status", ["pending", "referred"]);
      if (count) return json({ error: "This approver still has open requests. Move or finish them first." }, 400);
      const inUse = await permanentApproverInUse(admin, body.employeeId);
      if (inUse) return json({ error: inUse }, 400);
    }
  }

  const snapshot = await snapshotRequesterSetup(admin, body.employeeId);
  const { error: profileError } = await admin.from("employee_profile").update({
    employee_code: code, employee_name: body.employeeName.trim(),
    mobile_no: body.mobileNo?.trim() || null, role_id: role.role_id,
    department_id: body.departmentId ?? null, designation_id: body.designationId ?? null, branch_code: body.branchId ?? null,
    ...(extraRoleIds !== undefined ? { extra_role_ids: extraRoleIds } : {}),
  }).eq("employee_id", body.employeeId);
  if (profileError) return json({ error: profileError.message }, 400);

  const setupError = await saveRequesterSetup(admin, body.employeeId, rules, body.roleName === "Requester" ? sellingBranchIds : []);
  if (setupError) {
    // Put back what was there before.
    await restoreRequesterSetup(admin, body.employeeId, snapshot);
    await admin.from("employee_profile").update({
      employee_code: employee.employee_code, employee_name: employee.employee_name, mobile_no: employee.mobile_no,
      role_id: employee.role_id, department_id: employee.department_id, designation_id: employee.designation_id,
      branch_code: employee.branch_code, extra_role_ids: employee.extra_role_ids ?? [],
    }).eq("employee_id", body.employeeId);
    return json({ error: setupError }, 400);
  }
  return json({ message: "Employee updated successfully." });
});
