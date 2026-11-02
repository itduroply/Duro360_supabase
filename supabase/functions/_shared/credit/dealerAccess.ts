// Whether a Requester may work on a dealer: the dealer's selling branch must be
// one assigned to them. Used by every credit function that reads one dealer.
//
// deno-lint-ignore no-explicit-any
type Admin = any;

export async function requesterDealerAccess(admin: Admin, requesterEmployeeId: number, customerCode: string) {
  // The dealer's selling branch comes from dealer_outstanding when it has open
  // bills, else from dealer_directory, else from this year's dealer_sales, so a
  // dealer with no open bill, or a new one not yet in the directory, can still
  // be worked on. dealer_outstanding has one row per open document, so take the
  // first rather than .maybeSingle(), which errors on more than one match.
  const { data: customerRows, error } = await admin
    .from("dealer_outstanding").select("selling_branch").eq("customer_code", customerCode).limit(1);
  if (error) return { status: 500, error: error.message };
  let customerRow = customerRows?.[0];
  if (!customerRow) {
    const { data: directoryRows, error: directoryError } = await admin
      .from("dealer_directory").select("selling_branch").eq("customer_code", customerCode).limit(1);
    if (directoryError) return { status: 500, error: directoryError.message };
    customerRow = directoryRows?.[0];
  }
  if (!customerRow) {
    const { data: salesRows, error: salesError } = await admin
      .from("dealer_sales").select("selling_branch").eq("customer_code", customerCode).not("selling_branch", "is", null).limit(1);
    if (salesError) return { status: 500, error: salesError.message };
    customerRow = salesRows?.[0];
  }
  if (!customerRow) return { status: 404, error: "Customer not found." };

  const { data: assignedRows } = await admin
    .from("requester_selling_branch").select("selling_branch_id").eq("requester_employee_id", requesterEmployeeId);
  const assignedIds = (assignedRows ?? []).map((row: { selling_branch_id: number }) => row.selling_branch_id);
  const { data: assignedBranches } = await admin.from("selling_branches").select("name").in("id", assignedIds);
  const assignedNames = (assignedBranches ?? []).map((branch: { name: string }) => String(branch.name).toLowerCase());
  if (!assignedNames.includes(String(customerRow.selling_branch ?? "").toLowerCase())) {
    return { status: 403, error: "This customer's branch is not assigned to you." };
  }
  return null;
}
