// Mails about a complaint, written like a normal office mail: "Dear ...", one short paragraph, the
// complaint details with bold labels, and a line to open the portal. To and Cc are real mail headers.

import { appOrigin } from "../credit/auth.ts";

export type ComplaintRow = {
  id: string;
  complaint_no: string;
  origin: string;
  dealer_code: string;
  dealer_name: string;
  selling_branch?: string | null;
  branch_name?: string | null;
  customer_name?: string | null;
  customer_mobile?: string | null;
  invoice_no: string;
  invoice_date?: string | null;
  lines: unknown;
  amount: number | string;
  installation_context?: string | null;
  remarks?: string | null;
  filed_by_name?: string | null;
  created_at: string;
  current_approver_name?: string | null;
  manager_level?: number | null;
  requested_level?: number | null;
};

export type ComplaintMail =
  | { kind: "coordinator"; approverName: string }
  | { kind: "manager"; approverName: string; previousName?: string; previousRemark?: string | null }
  | { kind: "level"; approverName: string; previousName?: string; previousRemark?: string | null }
  | { kind: "factory"; approverName: string; previousName: string; previousRemark?: string | null }
  | { kind: "accounts"; approverName: string; previousName: string; previousRemark?: string | null }
  | { kind: "approved"; byName: string; remark?: string | null; cnNumber?: string | null }
  | { kind: "rejected"; byName: string; stage: "COORDINATOR" | "MANAGER" | "LEVEL" | "FACTORY" | "ACCOUNTS"; reason: string };

const GREEN = "#006400";
const FONT = "Arial,Helvetica,sans-serif";

function esc(value: unknown) {
  return String(value ?? "").replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}
const plain = (value: unknown) => {
  const text = String(value ?? "").trim();
  return text === "" ? "—" : text;
};
function money(value: unknown) {
  const n = Number(String(value ?? "").replaceAll(",", ""));
  return Number.isFinite(n) ? `Rs ${n.toLocaleString("en-IN", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}` : plain(value);
}
function when(value: unknown) {
  const at = new Date(String(value ?? ""));
  if (Number.isNaN(at.getTime())) return plain(value);
  return at.toLocaleString("en-IN", { timeZone: "Asia/Kolkata", day: "2-digit", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" });
}

type Row = [label: string, value: string];

// The complaint, as label and value lines.
function details(c: ComplaintRow): Row[] {
  const lines = Array.isArray(c.lines) ? (c.lines as Record<string, unknown>[]) : [];
  return [
    ["Complaint No", plain(c.complaint_no)],
    ["Filed on", when(c.created_at)],
    ["Filed by", plain(c.filed_by_name)],
    ["Origin", c.origin === "END_CUSTOMER" ? "End-Customer" : "Dealer"],
    ["Complaint Value", money(c.amount)],
    ["Dealer", `${plain(c.dealer_name)} (${plain(c.dealer_code)})`],
    ["Selling Branch", plain(c.selling_branch ?? c.branch_name)],
    ...(c.origin === "END_CUSTOMER" ? [["Customer", `${plain(c.customer_name)} · ${plain(c.customer_mobile)}`] as Row] : []),
    ["Invoice", `${plain(c.invoice_no)}${c.invoice_date ? ` · ${plain(c.invoice_date)}` : ""}`],
    ...lines.map((l, i): Row => [`Product ${i + 1}`, `${plain(l.item_name ?? l.brand)}${l.quantity ? ` · ${l.quantity} ${plain(l.uom)}` : ""}`]),
    ["Installation", plain(c.installation_context)],
    ["Remarks", plain(c.remarks)],
  ];
}

type Body = {
  to: string; // who "Dear ..." names
  intro: string; // the one paragraph that says what happened
  noteLabel?: string; // label for a remark or reason
  note?: string | null;
  ask: string; // what the reader should do now
};

// The mail the way a person would write it: Dear, paragraph, details, ask, regards.
function plainMail(c: ComplaintRow, b: Body, link: string) {
  const rows = details(c);
  const text = [
    `Dear ${b.to},`, "", b.intro, "",
    ...(b.note ? [`${b.noteLabel ?? "Remark"}: ${b.note}`, ""] : []),
    "COMPLAINT DETAILS",
    ...rows.map(([l, v]) => `${l}: ${v}`), "",
    b.ask, link, "",
    "Regards,", "Duroply Employee Portal", "",
    "This is an automated message. Please do not reply.",
  ].join("\n");

  const html = `<!doctype html>
<html><body style="margin:0;padding:16px;background:#FFFFFF;font:14px/1.5 ${FONT};color:#000000;">
<!--RECIPIENTS-->
<p style="margin:0 0 14px;">Dear ${esc(b.to)},</p>
<p style="margin:0 0 14px;">${esc(b.intro)}</p>${b.note ? `
<p style="margin:0 0 14px;"><b>${esc(b.noteLabel ?? "Remark")}:</b> ${esc(b.note)}</p>` : ""}
<p style="margin:0 0 6px;"><span style="background:${GREEN};color:#FFFFFF;font-weight:bold;padding:3px 10px;">Complaint Details</span></p>
<p style="margin:0 0 14px;">${rows.map(([l, v]) => `<b>${esc(l)}:</b> ${esc(v)}`).join("<br>")}</p>
<p style="margin:0 0 14px;">${esc(b.ask)} <a href="${esc(link)}" style="color:#0B57D0;">${esc(link)}</a></p>
<p style="margin:0 0 14px;">Regards,<br>Duroply Employee Portal</p>
<p style="margin:0;font-size:12px;color:#666666;">This is an automated message. Please do not reply.</p>
</body></html>`;
  return { text, html };
}

// Used only when the mail has to go out as one mail per person (the mail relay cannot Cc).
// It adds the To and Cc lines at the top so each reader still sees who else got it.
export function withRecipients(mail: { subject: string; text: string; html: string }, to: string[], cc: string[], copied: boolean) {
  if (cc.length === 0) return mail;
  const lines = [`To: ${to.join(", ")}`, `Cc: ${cc.join(", ")}`, ...(copied ? ["You are copied on this mail for your information."] : [])];
  return {
    subject: mail.subject,
    text: [...lines, "", mail.text].join("\n"),
    html: mail.html.replace("<!--RECIPIENTS-->", `<p style="margin:0 0 14px;color:#444444;">${lines.map((l) => esc(l)).join("<br>")}</p>`),
  };
}

export function buildComplaintEmail(c: ComplaintRow, mail: ComplaintMail) {
  // The mail opens the Complaints module after sign-in: My Approvals for someone who must act,
  // Complaint History for the filer who is only told the outcome.
  const page = mail.kind === "approved" || mail.kind === "rejected" ? "history" : "approvals";
  const link = `${appOrigin()}/open-complaint?page=${page}&id=${encodeURIComponent(c.id)}`;
  const dealer = plain(c.dealer_name);
  const amount = money(c.amount);
  const filer = plain(c.filed_by_name);
  const branch = String(c.selling_branch ?? c.branch_name ?? "").trim();
  const tail = `${c.complaint_no} · ${dealer}${branch ? ` · ${branch}` : ""} (${amount})`;
  // "Test" starts every subject while the complaint mails are being tested.
  const build = (subject: string, body: Body) => ({ subject: `Test ${subject}`, ...plainMail(c, body, link) });

  if (mail.kind === "coordinator") {
    return build(`Action Required for Complaint Coordinator — ${tail}`, {
      to: plain(mail.approverName),
      intro: `${filer} has filed complaint ${c.complaint_no} for ${dealer}. Please check the details and the evidence. After your review it goes to the approving manager.`,
      ask: "Please open the Employee Portal to review it:",
    });
  }
  if (mail.kind === "manager") {
    return build(`Action Required for Reporting Manager — ${tail}`, {
      to: plain(mail.approverName),
      intro: `${filer} has filed complaint ${c.complaint_no} for ${dealer}. The Complaint Coordinator has reviewed it. Please add your remarks. You can change the complaint value if it is not right. Then send the complaint on.`,
      noteLabel: `${plain(mail.previousName)}'s remark`,
      note: mail.previousRemark,
      ask: "Please open the Employee Portal to approve or reject it:",
    });
  }
  if (mail.kind === "level") {
    return build(`Complaint approval needed — ${tail}`, {
      to: plain(mail.approverName),
      intro: `${plain(mail.previousName)} has approved complaint ${c.complaint_no} for ${dealer}. The complaint value is ${amount}. It needs your approval.`,
      note: mail.previousRemark,
      ask: "Please open the Employee Portal to approve or reject it:",
    });
  }
  if (mail.kind === "factory") {
    return build(`Complaint for factory team — ${tail}`, {
      to: plain(mail.approverName),
      intro: `${plain(mail.previousName)} has approved complaint ${c.complaint_no} for ${dealer}. The complaint value is ${amount}, so it needs the factory team.`,
      note: mail.previousRemark,
      ask: "Please open the Employee Portal to approve or reject it:",
    });
  }
  if (mail.kind === "accounts") {
    return build(`Complaint for CN processing — ${tail}`, {
      to: plain(mail.approverName),
      intro: `${plain(mail.previousName)} has approved complaint ${c.complaint_no} for ${dealer}. It now needs the accounts team to process the CN. Attach the CN copy to approve and close it.`,
      note: mail.previousRemark,
      ask: "Please open the Employee Portal to process it:",
    });
  }
  if (mail.kind === "approved") {
    const cn = mail.cnNumber ? ` CN number: ${mail.cnNumber}.` : "";
    return build(`Complaint closed — ${tail}`, {
      to: filer,
      intro: `${plain(mail.byName)} of the accounts team has processed the CN and closed complaint ${c.complaint_no} for ${dealer}.${cn}`,
      note: mail.remark,
      ask: "You can see the complaint in the Employee Portal:",
    });
  }
  const who = mail.stage === "ACCOUNTS"
    ? `${plain(mail.byName)} of the accounts team`
    : mail.stage === "COORDINATOR"
      ? `${plain(mail.byName)}, the Complaint Coordinator,`
      : mail.stage === "FACTORY"
        ? `${plain(mail.byName)} of the factory team`
        : `${plain(mail.byName)}, an approving manager`;
  return build(`Complaint rejected — ${tail}`, {
    to: filer,
    intro: `${who} has rejected complaint ${c.complaint_no} for ${dealer}.`,
    noteLabel: "Reason",
    note: mail.reason,
    ask: "You can see the complaint in the Employee Portal:",
  });
}
