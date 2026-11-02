import { businessOfYear } from "../_shared/dealer-figures.ts";
import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { requesterDealerAccess } from "../_shared/credit/dealerAccess.ts";

type Body = { customerCode?: string };

// Indian financial year: April to March. A year is named by the calendar year
// it starts in, so 2026 means 1 April 2026 to 31 March 2027.
function currentFinancialYearStart() {
  const now = new Date();
  return now.getMonth() < 3 ? now.getFullYear() - 1 : now.getFullYear();
}

// dealer_outstanding and dealer_sales are this portal's copies of the open
// items and the sales lines, refreshed by the sync jobs. They are only read here.
serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();

  const { data: profile } = await admin.from("employee_profile").select("employee_id").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile) return json({ error: "Profile not found." }, 404);

  const body = await request.json() as Body;
  const customerCode = body.customerCode?.trim();
  if (!customerCode) return json({ error: "customerCode is required." }, 400);

  // Only let a requester pull performance for a dealer in a branch actually
  // assigned to them, the same gate as get-branch-customers.
  const denied = await requesterDealerAccess(admin, profile.employee_id, customerCode);
  if (denied) return json({ error: denied.error }, denied.status);

  // Business of one financial year, basic amount added up. The closed (previous)
  // year is read from dealer_sales_history, the open year from dealer_sales.
  const currentStart = currentFinancialYearStart();
  try {
    const [previousYearBusiness, currentYearBusiness] = await Promise.all([
      businessOfYear(admin, customerCode, currentStart - 1, true),
      businessOfYear(admin, customerCode, currentStart, false),
    ]);
    return json({ previousYearBusiness, currentYearBusiness });
  } catch (error) {
    console.error(error);
    return json({ error: error instanceof Error ? error.message : "Could not calculate performance figures." }, 500);
  }
});
