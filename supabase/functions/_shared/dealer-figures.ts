// Dealer figures used to prefill forms: credit limit and days, ageing buckets,
// total outstanding, and business of this and the last financial year.
// Same method as credit-get-branch-customers and credit-get-customer-performance
// (Dealer Unlocking). Reads dealer_outstanding, dealer_sales and dealer_sales_history;
// credit days from dealer_directory only.
// deno-lint-ignore no-explicit-any
type Admin = any;

function documentTime(value: unknown) {
  const time = new Date(String(value ?? "")).getTime();
  return Number.isNaN(time) ? -Infinity : time;
}

// Days since document_date. Buckets: 0-30, 31-60, 61-90, 91-120, 121-180, above 180.
// A missing date goes to the oldest bucket.
export const AGEING_LIMITS = [30, 60, 90, 120, 180];
export function ageingIndex(value: unknown, today: number) {
  const time = documentTime(value);
  if (time === -Infinity) return AGEING_LIMITS.length;
  const days = Math.floor((today - time) / 86400000);
  const index = AGEING_LIMITS.findIndex((limit) => days <= limit);
  return index === -1 ? AGEING_LIMITS.length : index;
}

// Indian financial year, April to March, named by the year it starts in.
export function currentFinancialYearStart(now = new Date()) {
  return now.getMonth() < 3 ? now.getFullYear() - 1 : now.getFullYear();
}

const PAGE_SIZE = 1000;
// dealer_sales holds the open financial year. Closed years are in
// dealer_sales_history (copy of the Launcher's sales_data). Use the history for a
// year when it has rows for it, otherwise dealer_sales.
async function sumYear(admin: Admin, table: string, code: string, startYear: number) {
  let total = 0;
  let rowCount = 0;
  for (let from = 0; ; from += PAGE_SIZE) {
    const { data, error } = await admin.from(table).select("basic_amount")
      .eq("customer_code", code)
      .gte("document_date", `${startYear}-04-01`).lt("document_date", `${startYear + 1}-04-01`)
      .order("src_id").range(from, from + PAGE_SIZE - 1);
    if (error) throw new Error(`${table}: ${error.message}`);
    for (const row of data ?? []) total += Number(row.basic_amount) || 0;
    rowCount += (data ?? []).length;
    if (!data || data.length < PAGE_SIZE) return { total, rowCount };
  }
}
export async function businessOfYear(admin: Admin, code: string, startYear: number, closed: boolean) {
  if (closed) {
    const history = await sumYear(admin, "dealer_sales_history", code, startYear);
    if (history.rowCount > 0) return history.total;
  }
  return (await sumYear(admin, "dealer_sales", code, startYear)).total;
}

export async function dealerFigures(admin: Admin, code: string) {
  // Credit days come only from dealer_directory (customer_master term_code -> payment_terms.days).
  const [{ data: rows, error }, { data: directory, error: directoryError }] = await Promise.all([
    admin.from("dealer_outstanding")
      .select("document_date, balance_due, credit_limit, as_on_date").eq("customer_code", code),
    admin.from("dealer_directory").select("credit_days").eq("customer_code", code).maybeSingle(),
  ]);
  if (error) throw new Error(`dealer_outstanding: ${error.message}`);
  if (directoryError) throw new Error(`dealer_directory: ${directoryError.message}`);

  const today = new Date();
  today.setUTCHours(0, 0, 0, 0);
  const ageing: number[] = new Array(AGEING_LIMITS.length + 1).fill(0);
  let latest: Record<string, unknown> | null = null;
  for (const row of rows ?? []) {
    if (!latest || documentTime(row.document_date) > documentTime(latest.document_date)) latest = row;
    ageing[ageingIndex(row.document_date, today.getTime())] += Number(row.balance_due) || 0;
  }

  const start = currentFinancialYearStart();
  const [previousYearBusiness, currentYearBusiness] = await Promise.all([
    businessOfYear(admin, code, start - 1, true), businessOfYear(admin, code, start, false),
  ]);
  return {
    creditLimit: latest ? latest.credit_limit : null,
    creditDays: directory?.credit_days ?? null,
    ageing,
    totalOutstanding: ageing.reduce((a, b) => a + b, 0),
    asOnDate: latest ? latest.as_on_date : null,
    previousYearBusiness,
    currentYearBusiness,
    previousYearLabel: `${start - 1}-${String(start).slice(2)}`,
    currentYearLabel: `${start}-${String(start + 1).slice(2)}`,
  };
}
