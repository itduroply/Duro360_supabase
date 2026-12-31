import { authenticatedUser, serveWithCors, adminClient, isActiveAdmin, json } from "../_shared/credit/auth.ts";
import { loadLevels } from "../_shared/credit/permanentApprovers.ts";

// dealer_directory is this portal's dealer list. It is only read here. The API
// returns at most 1000 rows per request, so read it page by page; a code that
// appears on more than one row is listed once.
async function loadDealers(admin: ReturnType<typeof adminClient>) {
  const pageSize = 1000;
  const byCode = new Map<string, string>();
  for (let from = 0; ; from += pageSize) {
    const { data, error } = await admin
      .from("dealer_directory")
      .select("customer_code, customer_name")
      .order("customer_code")
      .range(from, from + pageSize - 1);
    if (error) throw error;
    for (const row of data ?? []) {
      const code = String(row.customer_code ?? "").trim();
      if (code && !byCode.has(code)) byCode.set(code, String(row.customer_name ?? "").trim());
    }
    if (!data || data.length < pageSize) break;
  }
  return [...byCode].map(([code, name]) => ({ code, name })).sort((a, b) => a.name.localeCompare(b.name));
}

serveWithCors(async (request) => {
  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Unauthorized" }, 401);

  if (!(await isActiveAdmin(caller.id))) {
    return json({ error: "Only active admins can view employee data." }, 403);
  }

  const admin = adminClient();
  const [
    employeesResult,
    rolesResult,
    departmentsResult,
    designationsResult,
    branchesResult,
    approvalRulesResult,
    sellingBranchesResult,
    requesterSellingBranchesResult,
  ] = await Promise.all([
    admin
      .from("employee_profile")
      .select("employee_id, employee_code, employee_name, email, mobile_no, role_id, extra_role_ids, department_id, designation_id, branch_code, is_active")
      .eq("is_active", true)
      .order("employee_id", { ascending: false }),
    admin
      .from("mst_role")
      .select("role_id, role_name")
      .eq("is_active", true),
    admin
      .from("department")
      .select("id, name")
      .order("name"),
    admin
      .from("designation")
      .select("id, name")
      .order("name"),
    admin
      .from("branch_master")
      .select("branch_code, branch_name")
      .eq("disabled", "N")
      .order("branch_name"),
    admin
      .from("requester_approval_rule")
      .select("requester_approval_rule_id, requester_employee_id, condition_operator, amount_min, amount_max, days_operator, days_min, days_max, amount_days_join, approver_employee_id, second_approver_employee_id, priority")
      .eq("is_active", true)
      .order("priority"),
    admin
      .from("selling_branches")
      .select("id, name, code")
      .order("name"),
    admin
      .from("requester_selling_branch")
      .select("requester_employee_id, selling_branch_id"),
  ]);

  if (
    employeesResult.error ||
    rolesResult.error ||
    departmentsResult.error ||
    designationsResult.error ||
    branchesResult.error ||
    approvalRulesResult.error ||
    sellingBranchesResult.error ||
    requesterSellingBranchesResult.error
  ) {
    return json({ error: "Could not load employee data." }, 500);
  }

  let dealers: Awaited<ReturnType<typeof loadDealers>>;
  try { dealers = await loadDealers(admin); } catch {
    return json({ error: "Could not load dealers from the dealer directory." }, 500);
  }
  const ruleIds = (approvalRulesResult.data ?? []).map((rule) => rule.requester_approval_rule_id);
  const { data: ruleDealerRows, error: ruleDealerError } = ruleIds.length
    ? await admin.from("requester_approval_rule_dealer").select("requester_approval_rule_id, dealer_code, dealer_name").in("requester_approval_rule_id", ruleIds)
    : { data: [], error: null };
  if (ruleDealerError) return json({ error: "Could not load rule dealers." }, 500);
  const dealersByRule = new Map<number, Array<{ code: string; name: string }>>();
  for (const row of ruleDealerRows ?? []) {
    const list = dealersByRule.get(row.requester_approval_rule_id) ?? [];
    list.push({ code: row.dealer_code, name: row.dealer_name });
    dealersByRule.set(row.requester_approval_rule_id, list);
  }

  let permanentLevels: Awaited<ReturnType<typeof loadLevels>>;
  try { permanentLevels = await loadLevels(admin); } catch {
    return json({ error: "Could not load the Permanent approval levels." }, 500);
  }

  const roleNames = new Map((rolesResult.data ?? []).map((row) => [row.role_id, row.role_name]));
  const departmentNames = new Map((departmentsResult.data ?? []).map((row) => [row.id, row.name]));
  const designationNames = new Map((designationsResult.data ?? []).map((row) => [row.id, row.name]));
  const branchNames = new Map((branchesResult.data ?? []).map((row) => [row.branch_code, row.branch_name]));

  const employees = (employeesResult.data ?? []).map((employee) => ({
    ...employee,
    role_name: roleNames.get(employee.role_id) ?? "—",
    extra_role_names: ((employee.extra_role_ids as number[] | null) ?? [])
      .map((id) => roleNames.get(Number(id)) ?? roleNames.get(id)).filter(Boolean),
    department_name: departmentNames.get(employee.department_id) ?? "—",
    designation_name: designationNames.get(employee.designation_id) ?? "—",
    branch_name: branchNames.get(employee.branch_code) ?? "—",
  }));

  return json(
    {
      employees,
      departments: (departmentsResult.data ?? []).map((row) => ({ department_id: row.id, department_name: row.name })),
      designations: (designationsResult.data ?? []).map((row) => ({ designation_id: row.id, designation_name: row.name })),
      branches: (branchesResult.data ?? []).map((row) => ({ branch_id: row.branch_code, branch_name: row.branch_name })),
      approvalRules: (approvalRulesResult.data ?? []).map(({ requester_approval_rule_id, ...rule }) => ({
        ...rule,
        dealers: dealersByRule.get(requester_approval_rule_id) ?? [],
      })),
      dealers,
      // The Permanent approval levels, in order: [{ level, approverIds }].
      permanentLevels,
      sellingBranches: sellingBranchesResult.data,
      requesterSellingBranches: requesterSellingBranchesResult.data,
    },
    200
  );
});