import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";
import { requesterDealerAccess } from "../_shared/credit/dealerAccess.ts";
import { permanentInsight } from "../_shared/credit/permanentInsight.ts";

type Body = { customerCode?: string; financialYearStart?: number };

// The extra figures on a Permanent request: average actual payment days, last
// revision date and the Temporary unlock counts. Read only. Changing the
// financial year in the form calls this again with financialYearStart.
serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();

  const { data: profile } = await admin.from("employee_profile").select("employee_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile?.is_active) return json({ error: "Profile not found." }, 404);

  const body = await request.json() as Body;
  const customerCode = body.customerCode?.trim();
  if (!customerCode) return json({ error: "customerCode is required." }, 400);

  const denied = await requesterDealerAccess(admin, profile.employee_id, customerCode);
  if (denied) return json({ error: denied.error }, denied.status);

  try {
    return json(await permanentInsight(admin, customerCode, body.financialYearStart));
  } catch (error) {
    console.error(error);
    return json({ error: error instanceof Error ? error.message : "Could not work out the Permanent request figures." }, 500);
  }
});
