// Who gets a copy of a requisition email, and the files that travel with it.
//
// Every email about a requisition goes to one person (To) and copies the other
// approvers on that request (Cc), so everyone who can decide it sees what was
// said. The person who acted is never copied on their own action.
//
// Files uploaded on the portal travel with the mail as real attachments, read
// from the private credit-attachments bucket. Mail servers reject very large
// messages, so files are attached up to a total of MAX_MAIL_BYTES; any file
// past that is named in the mail with a note to open the portal.

import { type MailFile, type MailOutcome, sendMailBestEffort } from "./auth.ts";
import { type Attachment, BUCKET } from "./attachments.ts";
import { type Person } from "./permanentApprovers.ts";
import { type Decision, type EmailExtra, buildDecisionEmail } from "./requisitionEmail.ts";

// deno-lint-ignore no-explicit-any
type Admin = any;

export const MAX_MAIL_BYTES = 15 * 1024 * 1024;

type RequisitionLike = {
  requisition_id: string;
  assigned_to_employee_id: number;
  form_data: Record<string, unknown> | null;
};

// Every approver of a request, at every level, in level order. A Permanent
// request and a Temporary one sent to two approvers keep them in
// requisition_approver. A Temporary request with one approver has only the
// assigned person. Inactive people are left out.
export async function allApprovers(admin: Admin, req: RequisitionLike): Promise<Person[]> {
  const { data } = await admin.from("requisition_approver").select("approver_employee_id, level")
    .eq("requisition_id", req.requisition_id).order("level");
  const ids: number[] = data?.length
    ? [...new Set((data as { approver_employee_id: number }[]).map((r) => r.approver_employee_id))]
    : [req.assigned_to_employee_id];
  if (ids.length === 0) return [];
  const { data: people } = await admin.from("employee_profile")
    .select("employee_id, employee_name, email, is_active").in("employee_id", ids);
  const byId = new Map((people ?? []).map((p: { employee_id: number }) => [p.employee_id, p]));
  return ids
    .map((id) => byId.get(id) as { employee_id: number; employee_name: string; email: string | null; is_active: boolean } | undefined)
    .filter((p): p is { employee_id: number; employee_name: string; email: string | null; is_active: boolean } => Boolean(p?.is_active))
    .map((p) => ({ id: p.employee_id, name: p.employee_name, email: p.email }));
}

function toBase64(bytes: Uint8Array) {
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(binary);
}

export type MailFiles = { files: MailFile[]; attached: Attachment[]; skipped: Attachment[] };

// Reads the files of one message from storage, ready to attach. A file that
// cannot be read, or that would take the mail past MAX_MAIL_BYTES, is skipped
// and reported, never thrown: the mail still goes without it.
export async function loadMailFiles(admin: Admin, list: Attachment[] | null | undefined): Promise<MailFiles> {
  const files: MailFile[] = [];
  const attached: Attachment[] = [];
  const skipped: Attachment[] = [];
  let total = 0;
  for (const item of list ?? []) {
    try {
      if (total + (Number(item.size) || 0) > MAX_MAIL_BYTES) {
        skipped.push(item);
        continue;
      }
      const { data, error } = await admin.storage.from(BUCKET).download(item.path);
      if (error || !data) {
        console.warn("[notify] could not read attachment", item.path, error?.message);
        skipped.push(item);
        continue;
      }
      const bytes = new Uint8Array(await data.arrayBuffer());
      if (total + bytes.length > MAX_MAIL_BYTES) {
        skipped.push(item);
        continue;
      }
      total += bytes.length;
      attached.push(item);
      files.push({ name: item.name || item.path.split("/").pop() || "attachment", type: item.type || data.type || "application/octet-stream", base64: toBase64(bytes) });
    } catch (err) {
      console.warn("[notify] could not read attachment", item.path, err);
      skipped.push(item);
    }
  }
  return { files, attached, skipped };
}

type RequisitionForMail = RequisitionLike & { requester_employee_id: number };

// Everything a mail about one request needs beside its own text: the
// approvers to name, the Cc list (every approver but the one who acted and
// anyone in `exceptIds`), and the files to attach.
export type MailContext = { approvers: Person[]; cc: string[]; extra: EmailExtra; files: MailFile[] };

export async function mailContext(
  admin: Admin,
  req: RequisitionLike,
  actorEmployeeId: number | null,
  attachments: Attachment[] | null | undefined = [],
  exceptIds: number[] = [],
): Promise<MailContext> {
  const approvers = await allApprovers(admin, req);
  const skip = new Set<number | null>([actorEmployeeId, ...exceptIds]);
  const copied = approvers.filter((p) => !skip.has(p.id));
  const mail = await loadMailFiles(admin, attachments);
  return {
    approvers,
    cc: copied.filter((p) => p.email?.trim()).map((p) => p.email!.trim()),
    extra: {
      approverNames: approvers.map((p) => p.name),
      copiedTo: copied.map((p) => p.name),
      attachments: mail.attached,
      skipped: mail.skipped,
    },
    files: mail.files,
  };
}

// Tells the requester what an approver did: approved, rejected, or passed a
// Permanent request up a level. The other approvers of the request are copied.
// Best effort: the dashboard already shows the decision, so a mail failure
// never undoes it.
export async function notifyRequesterDecision(
  admin: Admin,
  req: RequisitionForMail,
  actor: { id: number; name: string },
  decision: Decision,
  attachments: Attachment[] = [],
  logLabel: string,
): Promise<MailOutcome> {
  try {
    const { data: requester } = await admin.from("employee_profile")
      .select("employee_name, email").eq("employee_id", req.requester_employee_id).maybeSingle();
    if (!requester?.email?.trim()) return { notified: false, error: "Requester has no email on file." };
    const context = await mailContext(admin, req, actor.id, attachments);
    const built = buildDecisionEmail(req.form_data ?? {}, requester.employee_name, actor.name, decision, context.extra);
    return await sendMailBestEffort(requester.email, built.subject, built.text, built.html, logLabel, { cc: context.cc, attachments: context.files });
  } catch (err) {
    console.error(`[${logLabel}] could not prepare the requester email:`, err);
    return { notified: false, error: String((err as Error)?.message ?? err) };
  }
}
