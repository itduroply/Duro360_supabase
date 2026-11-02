// Shared by credit-create-employee and credit-update-employee: the routing
// rules, selling branches and rule dealers of a Requester.
//
// Both functions check everything first (checkRequesterSetup) and write only
// after that, so a bad rule or branch is refused before anything is changed.
// saveRequesterSetup replaces the whole setup. If it fails half way, the
// caller puts the old setup back with restoreRequesterSetup.

import { adminClient } from "./auth.ts";

type Admin = ReturnType<typeof adminClient>;

export type ApprovalRule = {
  operator?: string;
  amount?: string | number;
  upperAmount?: string | number;
  // Optional days test on the dealer's Assigned days. Empty daysOperator = none.
  daysOperator?: string | null;
  days?: string | number | null;
  upperDays?: string | number | null;
  join?: string | null;
  approverId?: string | number;
  secondApproverId?: string | number | null;
  dealers?: Array<{ code?: string }>;
};

export function normalizeRules(rules: ApprovalRule[] | undefined) {
  if (!rules?.length) throw new Error("Add at least one approval rule for a Requester.");
  return rules.map((rule, index) => {
    const operator = rule.operator === "Between" ? "between" : rule.operator;
    const amountMin = Number(String(rule.amount ?? "").replace(/,/g, ""));
    const amountMax = operator === "between" ? Number(String(rule.upperAmount ?? "").replace(/,/g, "")) : null;
    const approverId = Number(rule.approverId);
    if (
      !["<", "<=", ">", ">=", "between"].includes(operator ?? "") ||
      !Number.isFinite(amountMin) || amountMin < 0 ||
      !Number.isInteger(approverId) ||
      (operator === "between" && (!Number.isFinite(amountMax) || amountMax! < amountMin))
    ) throw new Error(`Approval rule ${index + 1} is incomplete or invalid.`);
    // Optional days test. No operator means the rule looks at the amount only.
    const daysOperator = rule.daysOperator ? (rule.daysOperator === "Between" ? "between" : rule.daysOperator) : null;
    let daysMin: number | null = null;
    let daysMax: number | null = null;
    if (daysOperator) {
      daysMin = Number(String(rule.days ?? "").replace(/,/g, "").trim() || NaN);
      daysMax = daysOperator === "between" ? Number(String(rule.upperDays ?? "").replace(/,/g, "").trim() || NaN) : null;
      if (
        !["<", "<=", ">", ">=", "between"].includes(daysOperator) ||
        !Number.isInteger(daysMin) || daysMin < 0 ||
        (daysOperator === "between" && (!Number.isInteger(daysMax) || daysMax! < daysMin))
      ) throw new Error(`Approval rule ${index + 1} has an invalid days condition.`);
    }
    const join = rule.join === "OR" ? "OR" : "AND";
    // Optional. A rule has one approver, or two when a second is named.
    const hasSecond = rule.secondApproverId !== undefined && rule.secondApproverId !== null && String(rule.secondApproverId) !== "";
    const secondApproverId = hasSecond ? Number(rule.secondApproverId) : null;
    if (hasSecond && !Number.isInteger(secondApproverId)) throw new Error(`Approval rule ${index + 1} has an invalid second approver.`);
    if (secondApproverId === approverId) throw new Error(`Approval rule ${index + 1} names the same approver twice.`);
    const dealerCodes = Array.isArray(rule.dealers)
      ? [...new Set(rule.dealers.map((dealer) => String(dealer?.code ?? "").trim()).filter(Boolean))]
      : [];
    return {
      condition_operator: operator, amount_min: amountMin, amount_max: amountMax,
      days_operator: daysOperator, days_min: daysMin, days_max: daysMax, amount_days_join: join,
      approver_employee_id: approverId, second_approver_employee_id: secondApproverId,
      priority: index + 1, dealer_codes: dealerCodes,
    };
  });
}

export type NormalizedRule = ReturnType<typeof normalizeRules>[number];

// Read only. Returns a message when the setup is not acceptable, else null.
export async function checkRequesterSetup(admin: Admin, rules: NormalizedRule[], sellingBranchIds: number[]) {
  const approverIds = [...new Set(rules.flatMap((rule) => [rule.approver_employee_id, rule.second_approver_employee_id].filter((id): id is number => id !== null)))];
  const [{ data: approvers }, { data: approverRole }] = await Promise.all([
    admin.from("employee_profile").select("employee_id, role_id, is_active").in("employee_id", approverIds),
    admin.from("mst_role").select("role_id").eq("role_name", "Approver").maybeSingle(),
  ]);
  if (
    !approverRole || approvers?.length !== approverIds.length ||
    approvers.some((approver) => !approver.is_active || approver.role_id !== approverRole.role_id)
  ) return "Every selected routing approver must be an active Approver user.";

  const { data: validBranches } = await admin.from("selling_branches").select("id").in("id", sellingBranchIds);
  if (!validBranches || validBranches.length !== sellingBranchIds.length) {
    return "One or more selected Selling Branches are invalid.";
  }

  const codes = [...new Set(rules.flatMap((rule) => rule.dealer_codes))];
  if (codes.length > 0) {
    const { data: found, error } = await admin.from("dealer_directory").select("customer_code").in("customer_code", codes);
    if (error) return error.message;
    const known = new Set((found ?? []).map((row) => String(row.customer_code).trim()));
    if (codes.some((code) => !known.has(code))) return "One or more selected dealers are not in the dealer directory.";
  }
  return null;
}

// Replaces this employee's rules, rule dealers and selling branches. With no
// rules and no branches it just clears them (a non-Requester has none).
export async function saveRequesterSetup(admin: Admin, employeeId: number, rules: NormalizedRule[], sellingBranchIds: number[]) {
  // Deleting a rule also deletes its dealers (on delete cascade).
  const removedRules = await admin.from("requester_approval_rule").delete().eq("requester_employee_id", employeeId);
  if (removedRules.error) return removedRules.error.message;
  const removedBranches = await admin.from("requester_selling_branch").delete().eq("requester_employee_id", employeeId);
  if (removedBranches.error) return removedBranches.error.message;
  if (rules.length === 0 && sellingBranchIds.length === 0) return null;

  const { data: saved, error: rulesError } = await admin.from("requester_approval_rule")
    .insert(rules.map(({ dealer_codes: _dealerCodes, ...rule }) => ({ ...rule, requester_employee_id: employeeId })))
    .select("requester_approval_rule_id, priority");
  if (rulesError) return rulesError.message;

  const codes = [...new Set(rules.flatMap((rule) => rule.dealer_codes))];
  if (codes.length > 0) {
    // Names are read again from the dealer directory, so a saved dealer always
    // carries the directory's own code and name.
    const { data: directory, error: directoryError } = await admin.from("dealer_directory")
      .select("customer_code, customer_name").in("customer_code", codes);
    if (directoryError) return directoryError.message;
    const names = new Map((directory ?? []).map((row) => [String(row.customer_code).trim(), String(row.customer_name ?? "").trim()]));
    const ruleIdByPriority = new Map((saved ?? []).map((rule) => [rule.priority, rule.requester_approval_rule_id]));
    const { error: dealerError } = await admin.from("requester_approval_rule_dealer").insert(rules.flatMap((rule) =>
      rule.dealer_codes.map((code) => ({
        requester_approval_rule_id: ruleIdByPriority.get(rule.priority),
        dealer_code: code,
        dealer_name: names.get(code),
      }))));
    if (dealerError) return dealerError.message;
  }

  const { error: branchError } = await admin.from("requester_selling_branch")
    .insert(sellingBranchIds.map((id) => ({ requester_employee_id: employeeId, selling_branch_id: id })));
  return branchError?.message ?? null;
}

// A copy of the current setup, taken before it is replaced.
export async function snapshotRequesterSetup(admin: Admin, employeeId: number) {
  const { data: rules } = await admin.from("requester_approval_rule").select("*").eq("requester_employee_id", employeeId);
  const ruleIds = (rules ?? []).map((rule) => rule.requester_approval_rule_id);
  const { data: dealers } = ruleIds.length
    ? await admin.from("requester_approval_rule_dealer").select("*").in("requester_approval_rule_id", ruleIds)
    : { data: [] };
  const { data: branches } = await admin.from("requester_selling_branch").select("*").eq("requester_employee_id", employeeId);
  return { rules: rules ?? [], dealers: dealers ?? [], branches: branches ?? [] };
}

// Puts a snapshot back. Ids are written as they were, so nothing that points
// at them changes.
export async function restoreRequesterSetup(admin: Admin, employeeId: number, snapshot: Awaited<ReturnType<typeof snapshotRequesterSetup>>) {
  await admin.from("requester_approval_rule").delete().eq("requester_employee_id", employeeId);
  await admin.from("requester_selling_branch").delete().eq("requester_employee_id", employeeId);
  if (snapshot.rules.length) await admin.from("requester_approval_rule").insert(snapshot.rules);
  if (snapshot.dealers.length) await admin.from("requester_approval_rule_dealer").insert(snapshot.dealers);
  if (snapshot.branches.length) await admin.from("requester_selling_branch").insert(snapshot.branches);
}
