// The figures a Permanent credit limit request carries, worked out from data
// this portal already holds. Used by credit-get-permanent-insight (to fill the
// form) and credit-submit-requisition (to stamp the saved request, so the
// approvers see what the server found, not what the browser sent).
//
// deno-lint-ignore no-explicit-any
type Admin = any;

const PAGE_SIZE = 1000;
const DAY = 86400000;

// Today in India, as year, month (1-12) and 'YYYY-MM-DD'. Edge Functions run in
// UTC, which is a different date for the first hours of every Indian morning.
function indiaToday() {
  const now = new Date(Date.now() + 5.5 * 3600000);
  const year = now.getUTCFullYear();
  const month = now.getUTCMonth() + 1;
  return { year, month, iso: now.toISOString().slice(0, 10) };
}

// Indian financial year, April to March, named by the year it starts in.
export function financialYearStart(year: number, month: number) {
  return month >= 4 ? year : year - 1;
}

const fyLabel = (start: number) => `FY ${String(start).slice(2)}-${String(start + 1).slice(2)}`;

function dayNumber(value: unknown) {
  const time = new Date(String(value ?? "").slice(0, 10)).getTime();
  return Number.isNaN(time) ? null : Math.floor(time / DAY);
}

// Average days a dealer really took to pay, over the last 12 months. Each
// receipt line is one payment against one document: days = receipt date minus
// document date. The average is weighted by the amount, so a large late
// payment counts for more than a small one. Returns null when there is no
// receipt line with both dates.
export async function averagePaymentDays(admin: Admin, customerCode: string) {
  const today = indiaToday();
  const since = new Date(Date.now() - 365 * DAY).toISOString().slice(0, 10);
  let weighted = 0;
  let weight = 0;
  for (let from = 0; ; from += PAGE_SIZE) {
    const { data, error } = await admin.from("dealer_receipts")
      .select("voucher_date, document_date, net_amount")
      .eq("customer_code", customerCode)
      .gte("voucher_date", since).lte("voucher_date", today.iso)
      .order("src_id").range(from, from + PAGE_SIZE - 1);
    if (error) throw new Error(`dealer_receipts: ${error.message}`);
    for (const row of data ?? []) {
      const paid = dayNumber(row.voucher_date);
      const billed = dayNumber(row.document_date);
      const amount = Math.abs(Number(row.net_amount) || 0);
      if (paid === null || billed === null || amount === 0 || paid < billed) continue;
      weighted += (paid - billed) * amount;
      weight += amount;
    }
    if (!data || data.length < PAGE_SIZE) break;
  }
  return weight === 0 ? null : Math.round((weighted / weight) * 10) / 10;
}

// The Approved requests of one dealer, with their form. Older requests have no
// request type and were all Temporary.
async function approvedRequests(admin: Admin, customerCode: string) {
  const { data, error } = await admin.from("requisition")
    .select("form_data, updated_at, created_at")
    .eq("form_data->>dealerCode", customerCode).eq("status", "approved")
    .order("updated_at", { ascending: false }).limit(PAGE_SIZE);
  if (error) throw new Error(`requisition: ${error.message}`);
  return (data ?? []).map((row: { form_data: Record<string, unknown> | null; updated_at: string | null; created_at: string }) => ({
    form: row.form_data ?? {},
    permanent: row.form_data?.requestType === "Permanent",
    decidedAt: row.updated_at ?? row.created_at,
  }));
}

// When this dealer's credit limit was last made permanent: the date and time
// of that approval. A dealer with no earlier Permanent approval is being made
// permanent for the first time, and today is the date of this revision (a date
// only, there is no earlier approval to take a time from).
export function lastRevision(approved: Awaited<ReturnType<typeof approvedRequests>>) {
  const last = approved.find((r) => r.permanent);
  return last
    ? { date: new Date(last.decidedAt).toISOString(), isFirst: false }
    : { date: indiaToday().iso, isFirst: true };
}

// Approved Temporary unlocks. "This month" counts requests approved in the
// current calendar month. The quarters count requests by their valid up to
// date, inside one financial year. Average per month divides by the months of
// that quarter that have started, so a quarter in progress is not under-stated.
export function temporaryUnlocks(approved: Awaited<ReturnType<typeof approvedRequests>>, fyStart?: number) {
  const today = indiaToday();
  const currentFy = financialYearStart(today.year, today.month);
  const start = Number.isInteger(fyStart) ? Number(fyStart) : currentFy;
  const nowIndex = today.year * 12 + (today.month - 1);
  const temporary = approved.filter((r) => !r.permanent);

  const thisMonth = temporary.filter((r) => {
    const at = new Date(new Date(r.decidedAt).getTime() + 5.5 * 3600000);
    return at.getUTCFullYear() === today.year && at.getUTCMonth() + 1 === today.month;
  }).length;

  const countByMonth = new Map<number, number>();
  for (const r of temporary) {
    const match = String(r.form.validUpTo ?? "").match(/^(\d{4})-(\d{2})/);
    if (!match) continue;
    const index = Number(match[1]) * 12 + (Number(match[2]) - 1);
    countByMonth.set(index, (countByMonth.get(index) ?? 0) + 1);
  }

  const names = ["Apr - Jun", "Jul - Sep", "Oct - Dec", "Jan - Mar"];
  let total = 0;
  let totalMonths = 0;
  const quarters = names.map((range, q) => {
    const first = start * 12 + 3 + q * 3; // April of the FY is month index 3
    let count = 0;
    let months = 0;
    for (let i = first; i < first + 3; i++) {
      count += countByMonth.get(i) ?? 0;
      if (i <= nowIndex) months++;
    }
    total += count;
    totalMonths += months;
    return { label: `Q${q + 1}`, range, count, months, averagePerMonth: months ? Math.round((count / months) * 10) / 10 : null };
  });

  return {
    thisMonth,
    financialYear: { start, label: fyLabel(start) },
    quarters,
    total,
    months: totalMonths,
    averagePerMonth: totalMonths ? Math.round((total / totalMonths) * 10) / 10 : null,
    options: [currentFy, currentFy - 1, currentFy - 2].map((s) => ({ start: s, label: fyLabel(s) })),
  };
}

export async function permanentInsight(admin: Admin, customerCode: string, fyStart?: number) {
  // Average payment days is typed by the requester, so it is not worked out here.
  const approved = await approvedRequests(admin, customerCode);
  return {
    lastRevision: lastRevision(approved),
    temporaryUnlocks: temporaryUnlocks(approved, fyStart),
  };
}
