import { authenticatedUser, serveWithCors, adminClient, json } from "../_shared/credit/auth.ts";

type Body = { branchCode?: string };

// document_date sorts the rows of one customer_code; an unreadable or missing
// date sorts oldest so it never displaces a row that has a real date.
function documentTime(value: unknown) {
  const time = new Date(String(value ?? "")).getTime();
  return Number.isNaN(time) ? -Infinity : time;
}

// Ageing buckets by days since document_date, same method as the Sales MIS
// Ageing Summary: every open document's balance_due is added to one bucket.
// A missing or unreadable date goes to the oldest bucket, as in the MIS.
const AGEING_LIMITS = [30, 60, 90, 120, 180];
function ageingIndex(value: unknown, today: number) {
  const time = documentTime(value);
  if (time === -Infinity) return AGEING_LIMITS.length;
  const days = Math.floor((today - time) / 86400000);
  const index = AGEING_LIMITS.findIndex((limit) => days <= limit);
  return index === -1 ? AGEING_LIMITS.length : index;
}

// Every dealer with a sales line in this branch in the open financial year,
// one entry per customer_code. dealer_sales has one row per invoice line, and
// a branch can have tens of thousands of them, while the API returns at most
// 1000 rows per request. So the rows are counted first and then read page by
// page in parallel, ordered by src_id so the pages do not overlap.
// deno-lint-ignore no-explicit-any
async function salesDealers(admin: any, branchName: string) {
  const SALES_PAGE = 1000;
  const { count, error: countError } = await admin
    .from("dealer_sales").select("src_id", { count: "exact", head: true }).ilike("selling_branch", branchName);
  if (countError) throw new Error(countError.message);
  const pages = Math.ceil((count ?? 0) / SALES_PAGE);
  const results = await Promise.all(
    Array.from({ length: pages }, (_, i) =>
      admin.from("dealer_sales").select("customer_code, customer_name")
        .ilike("selling_branch", branchName).order("src_id")
        .range(i * SALES_PAGE, i * SALES_PAGE + SALES_PAGE - 1)
    ),
  );
  const names = new Map<string, string | null>();
  for (const { data, error } of results) {
    if (error) throw new Error(error.message);
    for (const row of data ?? []) {
      const code = String(row.customer_code ?? "").trim();
      if (code && (!names.has(code) || !names.get(code))) names.set(code, row.customer_name ?? null);
    }
  }
  return names;
}

// dealer_directory and dealer_outstanding are this portal's copies of the
// dealer master and the open items per customer, refreshed by the syncs.
// They are only read here.
serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();

  const { data: profile } = await admin.from("employee_profile").select("employee_id").eq("auth_user_id", caller.id).maybeSingle();
  if (!profile) return json({ error: "Profile not found." }, 404);

  const body = await request.json() as Body;
  const branchCode = body.branchCode?.trim();
  if (!branchCode) return json({ error: "branchCode is required." }, 400);

  // Only let a requester pull customers for a branch actually assigned to
  // them — otherwise the customer list of any branch could be read by
  // guessing its code.
  const { data: assignedRows } = await admin.from("requester_selling_branch").select("selling_branch_id").eq("requester_employee_id", profile.employee_id);
  const assignedIds = (assignedRows ?? []).map((row) => row.selling_branch_id);
  if (assignedIds.length === 0) return json({ error: "No Selling Branch is assigned to your account." }, 403);
  const { data: assignedBranch } = await admin.from("selling_branches").select("id, name").eq("code", branchCode).in("id", assignedIds).maybeSingle();
  if (!assignedBranch) return json({ error: "This branch is not assigned to you." }, 403);

  // The dealer list is every dealer of the branch in dealer_directory, plus
  // any dealer with sales in the branch this year, so a dealer with no open
  // bill, or a new one not yet in the directory, can still be picked. dealer_outstanding adds the
  // credit figures and ageing for dealers that do have open bills. Both tables
  // hold the branch NAME (e.g. "BIHAR"), not its code, so branchCode above is
  // only used to look up and authorize the branch.
  const [directoryResult, outstandingResult] = await Promise.all([
    admin
      .from("dealer_directory")
      .select("customer_code, customer_name, credit_limit, credit_days")
      .ilike("selling_branch", assignedBranch.name),
    admin
      .from("dealer_outstanding")
      .select("customer_code, customer_name, credit_limit, document_date, balance_due")
      .ilike("selling_branch", assignedBranch.name),
  ]);
  if (directoryResult.error) return json({ error: directoryResult.error.message }, 500);
  if (outstandingResult.error) return json({ error: outstandingResult.error.message }, 500);
  let salesNames: Map<string, string | null>;
  try {
    salesNames = await salesDealers(admin, assignedBranch.name);
  } catch (error) {
    return json({ error: error instanceof Error ? error.message : "Could not read the sales records." }, 500);
  }

  // dealer_outstanding holds one row per outstanding document, so a customer
  // with three open invoices arrives as three rows sharing one customer_code
  // and name. The requisition form needs each customer listed once: credit
  // figures come from the row with the newest document_date (a missing date
  // counts as oldest and never wins over a dated row), and every document's
  // balance_due is added into that customer's ageing buckets.
  const today = new Date();
  today.setUTCHours(0, 0, 0, 0);
  type Outstanding = NonNullable<typeof outstandingResult.data>[number];
  const latestByCode = new Map<string, Outstanding>();
  const ageingByCode = new Map<string, number[]>();
  for (const row of outstandingResult.data ?? []) {
    const code = String(row.customer_code ?? "").trim();
    if (!code) continue;
    const kept = latestByCode.get(code);
    if (!kept || documentTime(row.document_date) > documentTime(kept.document_date)) {
      latestByCode.set(code, row);
    }
    const ageing = ageingByCode.get(code) ?? new Array(AGEING_LIMITS.length + 1).fill(0);
    ageing[ageingIndex(row.document_date, today.getTime())] += Number(row.balance_due) || 0;
    ageingByCode.set(code, ageing);
  }

  // A dealer with open bills takes its limit from the newest open document.
  // A dealer with no open bill takes its limit from dealer_directory and has
  // zero in every ageing bucket. Credit days always come from dealer_directory
  // (customer_master term_code -> payment_terms.days); a dealer missing there has none.
  type Customer = { code: string; name: string | null; creditLimit: unknown; creditDays: unknown; ageing: number[] };
  const byCode = new Map<string, Customer>();
  for (const row of directoryResult.data ?? []) {
    const code = String(row.customer_code ?? "").trim();
    if (!code || byCode.has(code)) continue;
    const open = latestByCode.get(code);
    byCode.set(code, {
      code,
      name: row.customer_name ?? open?.customer_name ?? null,
      creditLimit: open?.credit_limit ?? row.credit_limit,
      creditDays: row.credit_days ?? null,
      ageing: ageingByCode.get(code) ?? new Array(AGEING_LIMITS.length + 1).fill(0),
    });
  }
  // A dealer with open bills that is missing from dealer_directory stays listed.
  for (const [code, open] of latestByCode) {
    if (byCode.has(code)) continue;
    byCode.set(code, {
      code,
      name: open.customer_name,
      creditLimit: open.credit_limit,
      creditDays: null,
      ageing: ageingByCode.get(code)!,
    });
  }

  // A new dealer can have sales this year before it reaches dealer_directory.
  // It stays listed too, with no limit or days and zero ageing.
  for (const [code, name] of salesNames) {
    if (byCode.has(code)) continue;
    byCode.set(code, {
      code,
      name,
      creditLimit: null,
      creditDays: null,
      ageing: new Array(AGEING_LIMITS.length + 1).fill(0),
    });
  }

  return json({
    customers: [...byCode.values()].sort((a, b) => String(a.name ?? "").localeCompare(String(b.name ?? ""))),
  });
});
