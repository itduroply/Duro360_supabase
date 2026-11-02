// View-only copies of approval mails.
//
// Some approvers have people who must see every request that reaches them,
// without acting on it. Those people get their own copy of the mail. The copy
// has no Approve or Reject link: the approval link carries the approver's own
// token, so it must never go to anyone else.
//
// Each copy is a separate mail, not a Cc header, because the mail relay
// ignores Cc. The approver's own mail is unchanged.

import { sendMailBestEffort } from "./auth.ts";
import { buildApprovalCopyEmail, type EmailExtra, type RequisitionForm } from "./requisitionEmail.ts";
import { type MailFile } from "./auth.ts";

// Approver email -> people who get a view-only copy. Keys in lower case.
const APPROVAL_MAIL_COPIES: Record<string, string[]> = {
  "akhilesh@duroply.com": ["shivani.dubey@duroply.com", "dippaman.samanta@duroply.com"],
};

export function approvalCopiesFor(approverEmail: string | null | undefined): string[] {
  const key = approverEmail?.trim().toLowerCase();
  if (!key) return [];
  return (APPROVAL_MAIL_COPIES[key] ?? []).filter((a) => a.toLowerCase() !== key);
}

// Sends the view-only copies for one approver's mail. Best effort: a failed
// copy is only logged and never affects the request or the approver's mail.
export async function sendApprovalCopies(input: {
  approverEmail: string | null | undefined;
  approverName: string;
  requesterName: string;
  form: RequisitionForm;
  previous?: { previousApproverName: string; previousRemark: string; level: number; totalLevels: number };
  extra?: EmailExtra;
  attachments?: MailFile[];
  logLabel: string;
}) {
  const copies = approvalCopiesFor(input.approverEmail);
  if (!copies.length) return;
  try {
    const built = buildApprovalCopyEmail(input.form, input.requesterName, input.approverName, input.previous, input.extra ?? {});
    await Promise.all(copies.map((address) =>
      sendMailBestEffort(address, built.subject, built.text, built.html, `${input.logLabel}:view-copy`, { attachments: input.attachments })
    ));
  } catch (err) {
    console.error(`[${input.logLabel}] could not send view-only copies:`, err);
  }
}
