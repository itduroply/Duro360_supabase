// WhatsApp message to an approver, sent through Kit19.
//
// This is the third channel for a credit limit request, beside the
// dashboard and the email. It is best effort: the request is already saved and
// on the dashboard, so a WhatsApp failure never undoes a submit.
//
// Secrets (set with `supabase secrets set`, never written in code):
//   KIT19_KEY        Kit19 API key
//   KIT19_USERNAME   Kit19 username
//   KIT19_TEMPLATE   optional, Temporary template name. Default: approval_request_template
//   KIT19_PERMANENT_TEMPLATE  optional, Permanent template name. Default: approval_requestnew
//
// The Temporary template has 10 body variables, in this order:
//   1 Branch                       6 Assigned Days
//   2 Dealer                       7 Total Outstanding
//   3 Current Year                 8 Amount to be Billed
//   4 Previous Year                9 Temporary Limit Amount
//   5 Assigned Limit              10 Expected payment receive date
//
// The Permanent template has 10 body variables, in this order:
//   1 Approver name                6 Assigned Limit
//   2 Branch                       7 Assigned Days
//   3 Dealer                       8 Total Outstanding
//   4 Current Year                 9 Proposed Limit, with the % increase
//   5 Previous Year               10 Proposed Credit Days
//
// Each template has two quick-reply buttons: index 0 Approve, index 1 Reject.
// With KIT19_BUTTON_PAYLOADS=on, each send gets a short random code. The
// buttons carry "approve:<code>" and "reject:<code>" as their payload, and the
// code is saved in whatsapp_message_log.reply_code. Kit19 sends the payload of
// a tap to the whatsapp-webhook function, which finds the message by that code.
//
// The switch is off by default. From 24 Dec 2026, Kit19 accepted messages with
// button payloads but they never reached the phone (only messages without the
// payload were delivered). Turn it on only after Kit19 confirms payloads work.

// deno-lint-ignore no-explicit-any
type Admin = any;

const KIT19_URL = "https://services.kit19.com/IMS/Whatsapp/Template";
const DEFAULT_TEMPLATE = "approval_request_template";
const DEFAULT_PERMANENT_TEMPLATE = "approval_requestnew";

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

// 16 letters and digits from a secure random source: about 95 bits, so it
// cannot be guessed, and short enough for any button payload limit.
const CODE_CHARS = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789";
export function newReplyCode(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return Array.from(bytes, (b) => CODE_CHARS[b % CODE_CHARS.length]).join("");
}

function buttonComponents(code: string) {
  return [
    { type: "button", sub_type: "quick_reply", index: "0", parameters: [{ type: "payload", payload: `approve:${code}` }] },
    { type: "button", sub_type: "quick_reply", index: "1", parameters: [{ type: "payload", payload: `reject:${code}` }] },
  ];
}

function number(value: unknown): number {
  const raw = String(value ?? "").replaceAll(",", "").trim();
  return raw === "" ? NaN : Number(raw);
}

// The 10 variables of the Permanent template, in template order.
export function permanentParams(form: Record<string, unknown>, approverName: string): string[] {
  const days = String(form.assignedDays ?? "").trim();
  const creditDays = String(form.proposedCreditDays ?? "").trim();
  const assigned = number(form.assignedLimit);
  const proposed = number(form.tempCreditAmount);
  // "Rs. 25,00,000 (25.0% increase)". No percent when there is no assigned limit.
  let proposedText = rupees(form.tempCreditAmount);
  if (Number.isFinite(assigned) && assigned > 0 && Number.isFinite(proposed)) {
    const change = ((proposed - assigned) / assigned) * 100;
    proposedText += ` (${Math.abs(change).toFixed(1)}% ${change < 0 ? "decrease" : "increase"})`;
  }
  return [
    clean(approverName),
    clean(`${form.branchCode ? `${form.branchCode} - ` : ""}${form.branchName ?? ""}`),
    clean(`${form.dealerCode ? `${form.dealerCode} - ` : ""}${form.dealerName ?? ""}`),
    rupees(form.currentYearBusiness),
    rupees(form.previousYearBusiness),
    rupees(form.assignedLimit),
    days === "" ? "NA" : `${days} days`,
    rupees(form.totalOutstanding),
    proposedText,
    creditDays === "" ? "NA" : `${creditDays} days`,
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
  approverName?: string;
  approverMobile: string | null;
  formData: Record<string, unknown>;
  // Test only (whatsapp-test-send): true or false overrides KIT19_BUTTON_PAYLOADS.
  buttons?: boolean;
}): Promise<WhatsAppOutcome> {
  const permanent = input.formData.requestType === "Permanent";
  const template = permanent
    ? Deno.env.get("KIT19_PERMANENT_TEMPLATE") || DEFAULT_PERMANENT_TEMPLATE
    : Deno.env.get("KIT19_TEMPLATE") || DEFAULT_TEMPLATE;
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

    const params = permanent
      ? permanentParams(input.formData, input.approverName ?? "")
      : approvalParams(input.formData);
    const code = newReplyCode();
    const bodyComponent = { type: "body", parameters: params.map((text) => ({ type: "text", text })) };
    const buildBody = (components: unknown[]) => ({
      key,
      username,
      name: "whatsapp",
      remarks: permanent ? "Permanent credit limit approval request" : "Temporary credit limit approval request",
      whatsapp: {
        to,
        type: "template",
        category: "UTILITY",
        recipient_type: "individual",
        template: {
          namespace: "",
          language: { policy: "deterministic", code: "en" },
          name: template,
          components,
        },
      },
    });

    // With the switch on, first try with the button payloads. If Kit19 refuses
    // that, send once more without them, so the approver still gets the message
    // and can act in the portal or by email.
    const usePayloads = input.buttons ?? Deno.env.get("KIT19_BUTTON_PAYLOADS") === "on";
    let attempt = await postToKit19(buildBody(usePayloads ? [bodyComponent, ...buttonComponents(code)] : [bodyComponent]));
    let withButtons = usePayloads;
    if (!attempt.ok && usePayloads) {
      console.error("[whatsapp] send with buttons refused, retrying without:", attempt.message);
      attempt = await postToKit19(buildBody([bodyComponent]));
      withButtons = false;
    }
    const providerResponse = typeof attempt.parsed === "object" ? attempt.parsed : { raw: attempt.raw };
    if (!attempt.ok) {
      console.error("[whatsapp]", attempt.message);
      await writeLog(admin, { ...base, to_number: to, status: "failed", error: attempt.message, params, provider_response: providerResponse });
      return { sent: false, error: attempt.message };
    }
    await writeLog(admin, {
      ...base,
      to_number: to,
      status: "sent",
      params,
      provider_response: providerResponse,
      reply_code: withButtons ? code : null,
      error: usePayloads && !withButtons ? "Sent without button payloads: Kit19 refused them." : null,
    });
    return { sent: true };
  } catch (err) {
    const message = String((err as Error)?.message ?? err);
    console.error("[whatsapp] send failed:", message);
    await writeLog(admin, { ...base, to_number: input.approverMobile, status: "failed", error: message });
    return { sent: false, error: message };
  }
}

// One call to Kit19. Kit19 may answer HTTP 200 with an error inside the body,
// so both are read. A refusal looks like {"success": false, "meta": {"http_code": 401, ...}}.
async function postToKit19(body: unknown): Promise<{ ok: boolean; raw: string; parsed: unknown; message: string }> {
  const res = await fetch(KIT19_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(15000),
  });
  const raw = await res.text();
  let parsed: unknown = raw;
  try { parsed = JSON.parse(raw); } catch { /* keep the text */ }
  const obj = typeof parsed === "object" && parsed !== null ? (parsed as Record<string, unknown>) : null;
  const meta = (obj?.meta ?? null) as Record<string, unknown> | null;
  const failedInBody = obj !== null && (
    obj.success === false || meta?.success === false ||
    /fail|error|invalid/i.test(String(obj.Status ?? obj.status ?? ""))
  );
  const ok = res.ok && !failedInBody;
  return { ok, raw, parsed, message: ok ? "" : `Kit19 refused the message (HTTP ${res.status}): ${raw.slice(0, 300)}` };
}
