// Builds every email about a credit limit requisition.
//
// Each mail carries the whole requisition, laid out the same way as the form
// on the dashboard, so the reader sees every figure in the inbox without
// opening anything. Above the form sits what the mail is about: the approval
// button for an approver, the decision or the query for the requester, or
// the requester's reply for the approver.
//
// Four mails:
//   buildApprovalEmail   to an approver, when a request reaches them
//   buildDecisionEmail   to the requester, when an approver approves or rejects
//   buildQueryEmail      to the requester, when an approver raises a query
//   buildQueryReplyEmail to an approver, when the requester replies
//
// The approval button leads to a page that asks for one confirming click; see
// the note on approval links in _shared/auth.ts for why a link cannot act on
// its own.

import { appOrigin } from "./auth.ts";

export type RequisitionForm = Record<string, unknown>;

// Things every mail may show beside the form: who the approvers of the
// request are, who else gets a copy of this mail, and the files that travel
// with it. `skipped` are files too large to attach; they are named with a note
// to open the portal.
export type EmailExtra = {
  approverNames?: string[];
  copiedTo?: string[];
  attachments?: { name: string; size?: number }[];
  skipped?: { name: string; size?: number }[];
  // True when the requester changed a request that was already with the approver.
  edited?: boolean;
};

const BRAND_GREEN = "#0B3C2D";
const BRAND_GOLD = "#C59B27";
const APPROVE_GREEN = "#0B3C2D";
const REJECT_RED = "#B3261E";
const PAGE_BG = "#EEF3F0";
const CARD_BORDER = "#E2E8E4";
const FOOTER_NOTE = "Automated message from the Duroply Dealer Management System. Please do not reply.";
const SIGNATURE = "— Duroply Dealer Management System";
const EYEBROW = "Duroply Industries · Dealer Management System";

// Every mail uses the two-column label/value grid, so the header, footer and
// every full-width row span two columns.
const COLS = 2;

function emailHeader(eyebrow: string, title: string) {
  return `
          <tr>
            <td colspan="${COLS}" style="padding:0;">
              <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
                <tr>
                  <td style="background:${BRAND_GREEN};padding:26px 28px 22px;">
                    <div style="display:inline-block;background:rgba(255,255,255,0.14);border:1px solid rgba(255,255,255,0.32);border-radius:20px;padding:4px 12px;font:700 10px/1.6 Arial,Helvetica,sans-serif;letter-spacing:.14em;text-transform:uppercase;color:#FFFFFF;margin-bottom:10px;">
                      ${esc(eyebrow)}
                    </div>
                    <div style="font:700 19px/1.35 Arial,Helvetica,sans-serif;color:#FFFFFF;">
                      ${esc(title)}
                    </div>
                  </td>
                </tr>
                <tr>
                  <td style="height:4px;line-height:4px;font-size:0;background:${BRAND_GOLD};">&nbsp;</td>
                </tr>
              </table>
            </td>
          </tr>`;
}

function emailFooter() {
  return `
          <tr>
            <td colspan="${COLS}" style="padding:20px 28px 26px;">
              <div style="height:1px;background:${CARD_BORDER};margin-bottom:16px;"></div>
              <div style="font:400 11px/1.6 Arial,Helvetica,sans-serif;color:#94A3A0;text-align:center;">
                ${esc(FOOTER_NOTE)}
              </div>
            </td>
          </tr>`;
}

function esc(value: unknown) {
  return String(value ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function plain(value: unknown) {
  const text = String(value ?? "").trim();
  return text === "" ? "—" : text;
}

// Amounts arrive from the form as strings, sometimes with grouping commas
// already in them. Strip those before formatting so "1,50,000" does not turn
// into NaN, and leave genuinely non-numeric text alone rather than showing 0.
function money(value: unknown) {
  const raw = String(value ?? "").replaceAll(",", "").trim();
  if (raw === "") return "—";
  const amount = Number(raw);
  if (!Number.isFinite(amount)) return plain(value);
  return `Rs ${amount.toLocaleString("en-IN", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
}

// A date, or a date and time when the value carries a time. Shown in India time.
function when(value: unknown) {
  const text = String(value ?? "").trim();
  if (text.length <= 10) return plain(text);
  const at = new Date(text);
  if (Number.isNaN(at.getTime())) return plain(text);
  return at.toLocaleString("en-IN", { timeZone: "Asia/Kolkata", day: "2-digit", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" });
}

function fileSize(size: unknown) {
  const n = Number(size);
  if (!Number.isFinite(n) || n <= 0) return "";
  if (n < 1024 * 1024) return ` (${Math.max(1, Math.round(n / 1024))} KB)`;
  return ` (${(n / (1024 * 1024)).toFixed(1)} MB)`;
}

// Every bucket key a requisition may carry, in display order: the current
// 30-day set (0-30 ... Above 180) and the earlier 0-15/16-30 set. Only the
// keys present on the requisition are shown. Requisitions older than both
// carry three range/amount pairs, which are still shown as they were saved.
const AGING_BUCKETS = [
  ["aging0To15", "0-15"], ["aging16To30", "16-30"], ["aging0To30", "0-30"], ["aging31To60", "31-60"],
  ["aging61To90", "61-90"], ["aging91To120", "91-120"], ["agingAbove120", "Above 120"],
  ["aging121To180", "121-180"], ["agingAbove180", "Above 180"],
];

function agingRows(form: RequisitionForm) {
  if (form.aging31To60 !== undefined) {
    return AGING_BUCKETS
      .filter(([key]) => form[key] !== undefined)
      .map(([key, label]) => ({ label: `Aging ${label} days`, value: money(form[key]) }));
  }
  return [1, 2, 3].map((n) => ({ label: `Aging ${plain(form[`aging${n}Range`])} days`, value: money(form[`aging${n}Amount`]) }));
}

type Row = { label: string; value: string; strong?: boolean };
type Section = { section: string; items: Row[] };

type UnlockQuarter = { label: string; range: string; count: number; averagePerMonth: number | null };
type UnlockSummary = { thisMonth?: number; financialYear?: { label?: string }; quarters?: UnlockQuarter[]; total?: number; averagePerMonth?: number | null };

// Permanent requests carry the dealer's payment record and Temporary unlock
// counts instead of the Temporary billing fields.
function permanentSections(form: RequisitionForm): Section[] {
  const unlocks = (form.temporaryUnlocks ?? {}) as UnlockSummary;
  const average = (value: number | null | undefined) => (value === null || value === undefined ? "—" : String(value));
  // The first level approver may change the limit and days. The dashboard
  // then shows what the requester asked for; so does the mail.
  const edited = form.limitEditedByName
    ? [{ label: `Requester asked for (changed by ${plain(form.limitEditedByName)})`, value: `${money(form.requestedCreditAmount)}${form.requestedCreditDays ? ` · ${plain(form.requestedCreditDays)} days` : ""}` }]
    : [];
  return [
    {
      section: "This request",
      items: [
        { label: "Request type", value: "Permanent" },
        { label: "Proposed Credit Limit", value: money(form.tempCreditAmount), strong: true },
        { label: "Proposed credit days", value: plain(form.proposedCreditDays), strong: true },
        ...edited,
        { label: "Average actual payment days", value: plain(form.averagePaymentDays) },
        { label: "Cheque bounce count", value: plain(form.chequeBounceCount) },
        { label: "Last revision date", value: when(form.lastRevisionDate) },
        { label: "Remark", value: plain(form.remark) },
      ],
    },
    {
      section: `Temporary unlock requests (${plain(unlocks.financialYear?.label)})`,
      items: [
        { label: "Unlocked this month", value: plain(unlocks.thisMonth) },
        ...(unlocks.quarters ?? []).map((q) => ({ label: `${q.label} (${q.range})`, value: `${q.count} · avg ${average(q.averagePerMonth)} per month` })),
        { label: "Financial year", value: `${plain(unlocks.total)} · avg ${average(unlocks.averagePerMonth)} per month`, strong: true },
      ],
    },
  ];
}

// The requisition as sections, in the order the dashboard shows them.
function formSections(form: RequisitionForm, requesterName: string, extra: EmailExtra): Section[] {
  const isPermanent = form.requestType === "Permanent";
  const approvers = extra.approverNames?.length
    ? [{ label: extra.approverNames.length > 1 ? "Approvers" : "Approver", value: extra.approverNames.join(", ") }]
    : [];
  const requestItems: Row[] = [
    { label: "Request type", value: form.requestType === "Permanent" ? "Permanent" : "Temporary" },
    { label: "Amount to be billed", value: money(form.amountToBeBilled) },
    { label: "Proposed Increase in Credit Limit", value: money(form.tempCreditAmount), strong: true },
    { label: "Valid up to", value: plain(form.validUpTo) },
    { label: "Days needed", value: plain(form.daysNeeded) },
    { label: "Expected payment receive date", value: plain(form.paymentReceiveDate) },
    { label: "Remark", value: plain(form.remark) },
  ];
  const formFiles = Array.isArray(form.attachments) ? (form.attachments as { name?: string; size?: number }[]) : [];
  return [
    {
      section: "Dealer",
      items: [
        { label: "Dealer name", value: plain(form.dealerName) },
        { label: "Dealer code", value: plain(form.dealerCode) },
        { label: "Branch", value: `${plain(form.branchName)} (${plain(form.branchCode)})` },
        { label: "Raised by", value: plain(requesterName) },
        ...approvers,
      ],
    },
    {
      section: "Business",
      items: [
        { label: "Current year business", value: money(form.currentYearBusiness) },
        { label: "Previous year business", value: money(form.previousYearBusiness) },
        { label: "Assigned credit limit", value: money(form.assignedLimit) },
        { label: "Assigned credit days", value: plain(form.assignedDays) },
      ],
    },
    {
      section: "Outstanding",
      items: [
        ...agingRows(form),
        { label: "Total outstanding", value: money(form.totalOutstanding), strong: true },
      ],
    },
    ...(isPermanent ? permanentSections(form) : [{ section: "This request", items: requestItems }]),
    ...(formFiles.length
      ? [{ section: "Files on the request", items: formFiles.map((f, i) => ({ label: `File ${i + 1}`, value: `${plain(f.name)}${fileSize(f.size)}` })) }]
      : []),
  ];
}

// The files that travel with this mail, as a section: attached ones first,
// then any too large to attach.
function attachmentSection(extra: EmailExtra): Section[] {
  const attached = (extra.attachments ?? []).map((f, i) => ({ label: `Attached file ${i + 1}`, value: `${plain(f.name)}${fileSize(f.size)}` }));
  const skipped = (extra.skipped ?? []).map((f, i) => ({ label: `File ${attached.length + i + 1} (too large to attach)`, value: `${plain(f.name)}${fileSize(f.size)} · open the portal to view it` }));
  const items = [...attached, ...skipped];
  return items.length ? [{ section: "Attachments with this mail", items }] : [];
}

function copiedRow(extra: EmailExtra): Section[] {
  return extra.copiedTo?.length ? [{ section: "Copy of this mail sent to", items: [{ label: "Cc", value: extra.copiedTo.join(", ") }] }] : [];
}

function sectionsText(sections: Section[]) {
  return sections.flatMap((section) => [
    section.section.toUpperCase(),
    ...section.items.map((item) => `  ${item.label}: ${item.value}`),
    "",
  ]);
}

function sectionsHtml(sections: Section[]) {
  return sections.map((section) => `
          <tr>
            <td colspan="${COLS}" style="padding:20px 28px 8px;">
              <span style="display:inline-block;font:700 10px/1.4 Arial,Helvetica,sans-serif;letter-spacing:.1em;text-transform:uppercase;color:${BRAND_GREEN};background:#EFF2F0;border-radius:20px;padding:4px 10px;">
                ${esc(section.section)}
              </span>
            </td>
          </tr>${section.items.map((item) => `
          <tr>
            <td style="padding:8px 8px 8px 28px;font:400 13px/1.5 Arial,Helvetica,sans-serif;color:#5A6B65;width:55%;">
              ${esc(item.label)}
            </td>
            <td style="padding:8px 28px 8px 8px;font:${item.strong ? "700 16px" : "600 13px"}/1.5 Arial,Helvetica,sans-serif;color:${item.strong ? BRAND_GREEN : "#1A1A1A"};text-align:right;">
              ${esc(item.value)}
            </td>
          </tr>`).join("")}`).join(`
          <tr><td colspan="${COLS}" style="padding:8px 28px 0;"><div style="height:1px;background:${CARD_BORDER};"></div></td></tr>`);
}

// A highlighted box for a remark, a query, a reply or a reason.
function noteHtml(label: string, message: string, tone: "gold" | "green" | "red") {
  const bg = tone === "gold" ? "#FFF7E6" : tone === "red" ? "#FDECEB" : "#EFF2F0";
  const border = tone === "gold" ? "#E8DFC8" : tone === "red" ? "#F0C6C2" : CARD_BORDER;
  const bar = tone === "gold" ? BRAND_GOLD : tone === "red" ? REJECT_RED : BRAND_GREEN;
  return `
          <tr>
            <td colspan="${COLS}" style="padding:16px 28px 4px;">
              <div style="font:700 10px/1.4 Arial,Helvetica,sans-serif;letter-spacing:.1em;text-transform:uppercase;color:#5A6B65;margin-bottom:6px;">${esc(label)}</div>
              <div style="background:${bg};border:1px solid ${border};border-left:4px solid ${bar};border-radius:10px;padding:16px 18px;font:600 14px/1.6 Arial,Helvetica,sans-serif;color:#1A1A1A;white-space:pre-wrap;">
                ${esc(message)}
              </div>
            </td>
          </tr>`;
}

function buttonHtml(href: string, label: string, color: string) {
  return `
          <tr>
            <td colspan="${COLS}" style="padding:20px 28px 8px;">
              <a href="${esc(href)}"
                 style="display:block;text-align:center;background:${color};color:#FFFFFF;text-decoration:none;font:700 15px/1 Arial,Helvetica,sans-serif;letter-spacing:.02em;padding:16px 10px;border-radius:12px;box-shadow:0 8px 18px rgba(11,60,45,0.28);">
                ${esc(label)}
              </a>
            </td>
          </tr>`;
}

function smallHtml(text: string) {
  return `
          <tr>
            <td colspan="${COLS}" style="padding:8px 28px 4px;font:400 12px/1.6 Arial,Helvetica,sans-serif;color:#7A8983;">
              ${text}
            </td>
          </tr>`;
}

function introHtml(html: string) {
  return `
          <tr>
            <td colspan="${COLS}" style="padding:24px 28px 4px;font:400 14px/1.6 Arial,Helvetica,sans-serif;color:#1A1A1A;">
              ${html}
            </td>
          </tr>`;
}

// The card every mail is built from: header, the rows given, footer.
function card(title: string, body: string) {
  return `<!doctype html>
<html>
<body style="margin:0;padding:0;background:${PAGE_BG};">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${PAGE_BG};padding:32px 12px;">
    <tr>
      <td align="center">
        <table role="presentation" width="600" cellpadding="0" cellspacing="0" style="max-width:600px;width:100%;background:#FFFFFF;border-radius:18px;overflow:hidden;border:1px solid ${CARD_BORDER};box-shadow:0 18px 44px rgba(11,60,45,0.12);">
${emailHeader(EYEBROW, title)}${body}
${emailFooter()}
        </table>
      </td>
    </tr>
  </table>
</body>
</html>`;
}

function link(token: string, action: "approve" | "reject") {
  return `${appOrigin()}/?approval_token=${encodeURIComponent(token)}&action=${action}`;
}

function dashboardLink() {
  return `${appOrigin()}/`;
}

const requestTypeOf = (form: RequisitionForm) => (form.requestType === "Permanent" ? "Permanent" : "Temporary");

// To an approver, the moment a request reaches them: on submit, or when a
// Permanent request moves up to their level.
export function buildApprovalEmail(
  form: RequisitionForm,
  requesterName: string,
  approverName: string,
  token: string,
  // Set when a Permanent request reaches a later level.
  previous?: { previousApproverName: string; previousRemark: string; level: number; totalLevels: number },
  extra: EmailExtra = {},
) {
  const sections = formSections(form, requesterName, extra);
  if (previous) {
    sections.unshift({
      section: "Earlier approval",
      items: [
        { label: `Level ${previous.level - 1} approved by`, value: plain(previous.previousApproverName) },
        { label: "Remark", value: plain(previous.previousRemark) },
      ],
    });
  }
  const all = [...sections, ...attachmentSection(extra), ...copiedRow(extra)];
  const isLast = previous ? previous.level >= previous.totalLevels : false;
  const stageNote = previous ? (isLast ? "final approval" : `level ${previous.level} approval`) : "approval";
  const dealer = plain(form.dealerName);
  const requestType = requestTypeOf(form);
  const edited = Boolean(extra.edited && !previous);
  const subject = `${edited ? "Updated: " : ""}${requestType} credit limit ${stageNote} needed — ${dealer} (${money(form.tempCreditAmount)})`;

  const text = [
    `Hello ${plain(approverName)},`,
    "",
    previous
      ? `${plain(requesterName)} raised a permanent credit limit request. ${plain(previous.previousApproverName)} has approved it. It now needs your ${isLast ? "final " : "level " + previous.level + " "}approval.`
      : edited
        ? `${plain(requesterName)} has changed a ${requestType.toLowerCase()} credit limit request that is waiting for your approval. The details below are the latest ones.`
        : `${plain(requesterName)} has raised a ${requestType.toLowerCase()} credit limit request that needs your approval.`,
    "",
    ...sectionsText(all),
    "Approve this request:",
    link(token, "approve"),
    "",
    "Reject this request:",
    link(token, "reject"),
    "",
    "Both links open a confirmation page. Nothing is decided until you confirm there.",
    "These links stop working after 7 days.",
    "",
    SIGNATURE,
  ].join("\n");

  const html = card(
    `${edited ? "Updated — " : ""}${requestType} Credit Limit — ${previous ? (isLast ? "Final Approval" : `Level ${previous.level} Approval`) : "Approval"} Needed`,
    introHtml(`Hello ${esc(plain(approverName))}, <strong>${esc(plain(requesterName))}</strong> has ${edited ? "changed" : "raised"} the request below for
              <strong>${esc(dealer)}</strong>.${previous ? ` <strong>${esc(plain(previous.previousApproverName))}</strong> has approved it, and it now needs your ${isLast ? "final" : `level ${previous.level}`} approval.` : ""}
              ${edited ? "These are the latest details. Please review them again." : "Every detail is here — you do not need to open anything to review it."}`) +
    sectionsHtml(all) +
    buttonHtml(link(token, "approve"), "View", APPROVE_GREEN) +
    smallHtml(`The button opens a confirmation page — nothing is decided until you confirm there.
              You will not be asked to sign in. The link expires in 7 days, after which you can still
              action the request from your dashboard.`),
  );

  return { subject, text, html };
}

// A view-only copy of the approval mail, for people who must see what reaches
// an approver but do not act on it. It has no Approve or Reject link.
export function buildApprovalCopyEmail(
  form: RequisitionForm,
  requesterName: string,
  approverName: string,
  previous?: { previousApproverName: string; previousRemark: string; level: number; totalLevels: number },
  extra: EmailExtra = {},
) {
  const sections = formSections(form, requesterName, extra);
  if (previous) {
    sections.unshift({
      section: "Earlier approval",
      items: [
        { label: `Level ${previous.level - 1} approved by`, value: plain(previous.previousApproverName) },
        { label: "Remark", value: plain(previous.previousRemark) },
      ],
    });
  }
  const all = [...sections, ...attachmentSection(extra)];
  const dealer = plain(form.dealerName);
  const requestType = requestTypeOf(form);
  const edited = Boolean(extra.edited && !previous);
  const subject = `For your information: ${edited ? "updated " : ""}${requestType.toLowerCase()} credit limit request with ${plain(approverName)} — ${dealer} (${money(form.tempCreditAmount)})`;
  const summary = `${plain(requesterName)} has ${edited ? "changed" : "raised"} a ${requestType.toLowerCase()} credit limit request for ${dealer}. It is waiting for approval by ${plain(approverName)}.`;

  const text = [
    "Hello,",
    "",
    summary,
    "This copy is for your information only. No action is needed from you.",
    "",
    ...sectionsText(all),
    SIGNATURE,
  ].join("\n");

  const html = card(
    `${requestType} Credit Limit — For Your Information`,
    introHtml(`${esc(summary)}<br>This copy is for your information only. No action is needed from you.`) +
    sectionsHtml(all),
  );

  return { subject, text, html };
}

// What an approver did to the request.
export type Decision =
  | { kind: "approved"; remark: string }
  | { kind: "rejected"; reason: string }
  // A Permanent request approved below its last level: it now waits at the
  // next level, with the people named.
  | { kind: "forwarded"; remark: string; level: number; totalLevels: number; nextNames: string[] };

// To the requester, when an approver approves or rejects their request, or
// passes a Permanent request up a level.
export function buildDecisionEmail(
  form: RequisitionForm,
  requesterName: string,
  actorName: string,
  decision: Decision,
  extra: EmailExtra = {},
) {
  const dealer = plain(form.dealerName);
  const requestType = requestTypeOf(form);
  const all = [...formSections(form, requesterName, extra), ...attachmentSection(extra), ...copiedRow(extra)];

  const headline = decision.kind === "approved"
    ? `${requestType} Credit Limit — Approved`
    : decision.kind === "rejected"
      ? `${requestType} Credit Limit — Rejected`
      : `${requestType} Credit Limit — Level ${decision.level - 1} Approved`;
  const subject = decision.kind === "approved"
    ? `Approved: ${requestType.toLowerCase()} credit limit request — ${dealer} (${money(form.tempCreditAmount)})`
    : decision.kind === "rejected"
      ? `Rejected: ${requestType.toLowerCase()} credit limit request — ${dealer} (${money(form.tempCreditAmount)})`
      : `Level ${decision.level - 1} approved: permanent credit limit request — ${dealer} (${money(form.tempCreditAmount)})`;

  const summary = decision.kind === "approved"
    ? `${plain(actorName)} has approved your ${requestType.toLowerCase()} credit limit request for ${dealer}.`
    : decision.kind === "rejected"
      ? `${plain(actorName)} has rejected your ${requestType.toLowerCase()} credit limit request for ${dealer}.`
      : `${plain(actorName)} has approved your permanent credit limit request for ${dealer} at level ${decision.level - 1} of ${decision.totalLevels}. It now waits for level ${decision.level} approval by ${decision.nextNames.join(", ") || "—"}.`;
  const noteLabel = decision.kind === "rejected" ? "Reason" : "Approver's remark";
  const noteText = decision.kind === "rejected" ? decision.reason : decision.remark;

  const text = [
    `Hello ${plain(requesterName)},`,
    "",
    summary,
    "",
    `${noteLabel}:`,
    noteText,
    "",
    ...sectionsText(all),
    "Open your dashboard to see the request:",
    dashboardLink(),
    "",
    SIGNATURE,
  ].join("\n");

  const html = card(
    headline,
    introHtml(`Hello ${esc(plain(requesterName))}, ${esc(summary)}`) +
    noteHtml(noteLabel, noteText, decision.kind === "rejected" ? "red" : "green") +
    sectionsHtml(all) +
    buttonHtml(dashboardLink(), "Open Dashboard", decision.kind === "rejected" ? REJECT_RED : APPROVE_GREEN),
  );

  return { subject, text, html };
}

function replyLink(token: string) {
  return `${appOrigin()}/?query_token=${encodeURIComponent(token)}`;
}

// To the requester, when an approver raises a query instead of deciding.
// Carries the query and a reply link, so the requester does not need to be
// signed in to answer it.
export function buildQueryEmail(
  form: RequisitionForm,
  requesterName: string,
  approverName: string,
  queryMessage: string,
  token: string,
  extra: EmailExtra = {},
) {
  const dealer = plain(form.dealerName);
  const requestType = requestTypeOf(form);
  const all = [...formSections(form, requesterName, extra), ...attachmentSection(extra), ...copiedRow(extra)];
  const subject = `Query on your credit limit request — ${dealer}`;

  const text = [
    `Hello ${plain(requesterName)},`,
    "",
    `${plain(approverName)} has a query on your ${requestType.toLowerCase()} credit limit request for ${dealer} and needs your reply before deciding it.`,
    "",
    "Their query:",
    queryMessage,
    "",
    ...sectionsText(all),
    "Reply to this query:",
    replyLink(token),
    "",
    "This link opens a page where you can read the full request and send your reply. The request stays open until you reply.",
    "These links stop working after 7 days — after that, reply from your dashboard instead.",
    "",
    SIGNATURE,
  ].join("\n");

  const html = card(
    "Query on Your Credit Limit Request",
    introHtml(`Hello ${esc(plain(requesterName))}, <strong>${esc(plain(approverName))}</strong> has a query on your request for
              <strong>${esc(dealer)}</strong> and needs your reply before deciding it.`) +
    noteHtml("Their query", queryMessage, "gold") +
    sectionsHtml(all) +
    buttonHtml(replyLink(token), "Reply to this Query", APPROVE_GREEN) +
    smallHtml(`The request stays open until you reply. You will not be asked to sign in. This link expires in 7
              days, after which you can still reply from your dashboard.`),
  );

  return { subject, text, html };
}

// To an approver, once the requester has replied to a query: the request is
// back for review, with the reply inline.
export function buildQueryReplyEmail(
  form: RequisitionForm,
  approverName: string,
  requesterName: string,
  replyMessage: string,
  extra: EmailExtra = {},
) {
  const dealer = plain(form.dealerName);
  const all = [...formSections(form, requesterName, extra), ...attachmentSection(extra), ...copiedRow(extra)];
  const subject = `Reply received on your query — ${dealer}`;

  const text = [
    `Hello ${plain(approverName)},`,
    "",
    `${plain(requesterName)} has replied to your query on the credit limit request for ${dealer}. It is back with you for review.`,
    "",
    "Their reply:",
    replyMessage,
    "",
    ...sectionsText(all),
    "Open your dashboard to review the full request and the complete query/reply history, then approve, reject, or ask a further query.",
    dashboardLink(),
    "",
    SIGNATURE,
  ].join("\n");

  const html = card(
    "Reply Received — Back for Your Review",
    introHtml(`Hello ${esc(plain(approverName))}, <strong>${esc(plain(requesterName))}</strong> has replied to your query on the
              request for <strong>${esc(dealer)}</strong>. It is back with you for review.`) +
    noteHtml("Their reply", replyMessage, "green") +
    sectionsHtml(all) +
    buttonHtml(dashboardLink(), "Open Dashboard", APPROVE_GREEN) +
    smallHtml(`Open your dashboard to see the full request and the complete query/reply history, then approve,
              reject, or ask a further query.`),
  );

  return { subject, text, html };
}
