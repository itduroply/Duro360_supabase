// WhatsApp message to an approver, sent through Kit19.
//
// This is the third channel for a new credit limit request, beside the
// dashboard and the email. It is best effort: the request is already saved and
// on the dashboard, so a WhatsApp failure never undoes a submit.
//
// Secrets (set with `supabase secrets set`, never written in code):
//   KIT19_KEY        Kit19 API key
//   KIT19_USERNAME   Kit19 username
//   KIT19_TEMPLATE   optional, template name. Default: approval_request_template
//
// The template has 10 body variables, in this order:
//   1 Branch                       6 Assigned Days
//   2 Dealer                       7 Total Outstanding
//   3 Current Year                 8 Amount to be Billed
//   4 Previous Year                9 Temporary Limit Amount
//   5 Assigned Limit              10 Expected payment receive date

// deno-lint-ignore no-explicit-any
type Admin = any;

const KIT19_URL = "https://services.kit19.com/IMS/Whatsapp/Template";
const DEFAULT_TEMPLATE = "approval_request_template";

export type WhatsAppOutcome = { sent: boolean; skipped?: boolean; error?: string };

// 1,23,456 style, as the dashboard shows it. Text that is not a number is kept.
function rupees(value: unknown): string {
  const raw = String(value ?? "").replaceAll(",", "").trim();
  if (raw === "") return "NA";
  const n = Number(raw);
  if (!Number.isFinite(n)) return clean(value);
  return `Rs. ${Math.round(n).toLocaleString("en-IN")}`;
}

// WhatsApp rejects an empty variable, and rejects line breaks, tabs and runs of
// more than 4 spaces inside one. Empty becomes "NA".
function clean(value: unknown): string {
  const text = String(value ?? "").replace(/[\r\n\t]+/g, " ").replace(/ {2,}/g, " ").trim();
  return text === "" ? "NA" : text.slice(0, 200);
}

// Kit19 wants the number with country code and no plus: 919599881068.
// A 10 digit Indian number gets 91 in front. Anything else is refused.
export function whatsappNumber(raw: string | null | undefined): string | null {
  const digits = String(raw ?? "").replace(/\D/g, "");
  if (digits.length === 10) return `91${digits}`;
  if (digits.length === 12 && digits.startsWith("91")) return digits;
  if (digits.length === 11 && digits.startsWith("0")) return `91${digits.slice(1)}`;
  return null;
}

// The 10 variables, in template order.
export function approvalParams(form: Record<string, unknown>): string[] {
  const days = String(form.assignedDays ?? "").trim();
  return [
    clean(`${form.branchCode ? `${form.branchCode} - ` : ""}${form.branchName ?? ""}`),
    clean(`${form.dealerCode ? `${form.dealerCode} - ` : ""}${form.dealerName ?? ""}`),
    rupees(form.currentYearBusiness),
    rupees(form.previousYearBusiness),
    rupees(form.assignedLimit),
    days === "" ? "NA" : `${days} Days`,
    rupees(form.totalOutstanding),
    rupees(form.amountToBeBilled),
    rupees(form.tempCreditAmount),
    clean(form.paymentReceiveDate),
  ];
}

async function writeLog(admin: Admin, row: Record<string, unknown>) {
  try {
    const { error } = await admin.from("whatsapp_message_log").insert(row);
    if (error) console.error("[whatsapp] could not write log:", error.message);
  } catch (err) {
    console.error("[whatsapp] could not write log:", err);
  }
}

export async function sendApprovalWhatsApp(admin: Admin, input: {
  requisitionId: string;
  approverEmployeeId: number;
  approverMobile: string | null;
  formData: Record<string, unknown>;
}): Promise<WhatsAppOutcome> {
  const template = Deno.env.get("KIT19_TEMPLATE") || DEFAULT_TEMPLATE;
  const base = { requisition_id: input.requisitionId, approver_employee_id: input.approverEmployeeId, template_name: template };
  try {
    const key = Deno.env.get("KIT19_KEY");
    const username = Deno.env.get("KIT19_USERNAME");
    if (!key || !username) {
      await writeLog(admin, { ...base, status: "skipped", error: "KIT19_KEY or KIT19_USERNAME is not set." });
      return { sent: false, skipped: true, error: "WhatsApp is not configured on this project." };
    }
    const to = whatsappNumber(input.approverMobile);
    if (!to) {
      await writeLog(admin, { ...base, to_number: input.approverMobile, status: "skipped", error: "Approver has no valid mobile number." });
      return { sent: false, skipped: true, error: "The approver has no valid mobile number on file." };
    }

    const params = approvalParams(input.formData);
    const body = {
      key,
      username,
      name: "whatsapp",
      remarks: "Temporary credit limit approval request",
      whatsapp: {
        to,
        type: "template",
        category: "UTILITY",
        recipient_type: "individual",
        template: {
          namespace: "",
          language: { policy: "deterministic", code: "en" },
          name: template,
          components: [{ type: "body", parameters: params.map((text) => ({ type: "text", text })) }],
        },
      },
    };

    const res = await fetch(KIT19_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(15000),
    });
    const raw = await res.text();
    let parsed: unknown = raw;
    try { parsed = JSON.parse(raw); } catch { /* keep the text */ }
    // Kit19 may answer HTTP 200 with an error inside the body, so read both.
    // Kit19 reports a refusal as {"success": false, "meta": {"http_code": 401, ...}}.
    const obj = typeof parsed === "object" && parsed !== null ? (parsed as Record<string, unknown>) : null;
    const meta = (obj?.meta ?? null) as Record<string, unknown> | null;
    const failedInBody = obj !== null && (
      obj.success === false || meta?.success === false ||
      /fail|error|invalid/i.test(String(obj.Status ?? obj.status ?? ""))
    );
    if (!res.ok || failedInBody) {
      const message = `Kit19 refused the message (HTTP ${res.status}): ${raw.slice(0, 300)}`;
      console.error("[whatsapp]", message);
      await writeLog(admin, { ...base, to_number: to, status: "failed", error: message, params, provider_response: typeof parsed === "object" ? parsed : { raw } });
      return { sent: false, error: message };
    }
    await writeLog(admin, { ...base, to_number: to, status: "sent", params, provider_response: typeof parsed === "object" ? parsed : { raw } });
    return { sent: true };
  } catch (err) {
    const message = String((err as Error)?.message ?? err);
    console.error("[whatsapp] send failed:", message);
    await writeLog(admin, { ...base, to_number: input.approverMobile, status: "failed", error: message });
    return { sent: false, error: message };
  }
}
