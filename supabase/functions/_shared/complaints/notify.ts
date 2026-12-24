// Who gets which complaint mail, and the sending.
//
// The relay cannot Cc, so each person gets their own mail with a To/Cc block on top (see send()).
//
//   filed        Complaint Coordinator(s) in To. Cc: the reporting manager (level 1) only.
//   coordinator  The Coordinator approved. The reporting manager is in To. Cc: the filer and the
//   approved     level approver.
//   closed       The accounts team closed it. The filer is in To. Cc: the Coordinators and every
//                person who decided it.
//
// Mail is best effort: a mail that fails never undoes a decision.

import { adminClient, canCcNatively, sendMailBestEffort } from "../credit/auth.ts";
import { type ComplaintRow, buildComplaintEmail, withRecipients } from "./email.ts";

type Admin = ReturnType<typeof adminClient>;
export type NotifyOutcome = { notified: boolean; error?: string };

const COLUMNS =
  "id, complaint_no, origin, dealer_code, dealer_name, selling_branch, branch_name, customer_name, customer_mobile, invoice_no, invoice_date, lines, amount, installation_context, remarks, filed_by, filed_by_name, created_at, status, current_approver_id, current_approver_name, manager_level, requested_level";

type Person = { id: string; name: string | null; email: string | null };

async function loadComplaint(admin: Admin, id: string) {
  const { data } = await admin.from("complaints").select(COLUMNS).eq("id", id).maybeSingle();
  return data as (ComplaintRow & { filed_by: string; current_approver_id: string | null }) | null;
}

async function people(admin: Admin, ids: (string | null | undefined)[]): Promise<Person[]> {
  const list = [...new Set(ids.filter((i): i is string => Boolean(i)))];
  if (list.length === 0) return [];
  const { data } = await admin.from("profiles").select("id, name, email, status").in("id", list).eq("status", "ACTIVE");
  return (data ?? []) as Person[];
}

const emailsOf = (list: Person[]) => list.map((p) => p.email?.trim() ?? "").filter(Boolean);

async function coordinators(admin: Admin): Promise<Person[]> {
  const { data } = await admin.from("complaint_coordinator_member").select("profile_id");
  return await people(admin, (data ?? []).map((r: { profile_id: string }) => r.profile_id));
}

// The approvers after L1 for the complaint value (migration 20261223120000): the L2 person,
// or every L3 / L4 approver. Empty when the complaint goes straight to accounts.
async function levelApprovers(admin: Admin, c: ComplaintRow & { filed_by: string }): Promise<Person[]> {
  const { data: m1 } = await admin.rpc("complaint_manager_at", { p_filer: c.filed_by, p_wanted: 1, p_branch: null });
  const first = Array.isArray(m1) ? m1[0] : m1;
  const { data: t } = await admin.rpc("complaint_level_target", { p_l1: first?.approver_id ?? null, p_amount: Number(c.amount), p_actor: null });
  const target = Array.isArray(t) ? t[0] : t;
  if (!target?.level) return [];
  if (target.approver_id) return await people(admin, [target.approver_id]);
  const { data: pool } = await admin.from("complaint_route_level_member").select("profile_id").eq("level", `L${target.level}`).eq("is_active", true);
  return await people(admin, (pool ?? []).map((r: { profile_id: string }) => r.profile_id));
}

const unique = (list: string[], skip: string[] = []) => {
  const seen = new Set(skip.map((a) => a.toLowerCase()));
  return list.filter((a) => {
    const key = a.toLowerCase();
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
};

// Every complaint mail is also copied, hidden (Bcc), to this mailbox so the company keeps a copy.
const ARCHIVE_BCC = "duro360@duroply.com";

// With this project's own SMTP login the mail goes out once, with real To and Cc headers. The mail relay
// ignores Cc, so without SMTP every person gets their own mail, showing who it is To and who is Cc.
async function send(admin: Admin, to: string[], cc: string[], mail: { subject: string; text: string; html: string }, label: string): Promise<NotifyOutcome> {
  const toList = unique(to);
  if (toList.length === 0) return { notified: false, error: "No email address on file." };
  const ccList = unique(cc, toList);
  // Own SMTP login: one real mail with To and Cc headers.
  if (canCcNatively()) {
    const [first, ...rest] = toList;
    return await sendMailBestEffort(first, mail.subject, mail.text, mail.html, label, { cc: unique([...rest, ...ccList], [first]), bcc: [ARCHIVE_BCC] });
  }
  const { data } = await admin.from("profiles").select("name, email").in("email", [...toList, ...ccList]);
  const nameOf = (address: string) =>
    ((data ?? []) as { name: string | null; email: string | null }[]).find((p) => p.email?.toLowerCase() === address.toLowerCase())?.name || address;
  const toNames = toList.map(nameOf);
  const ccNames = ccList.map(nameOf);
  const results = await Promise.all([
    ...toList.map((a) => sendMailBestEffort(a, mail.subject, ...bodyOf(withRecipients(mail, toNames, ccNames, false)), label)),
    ...ccList.map((a) => sendMailBestEffort(a, mail.subject, ...bodyOf(withRecipients(mail, toNames, ccNames, true)), `${label}-cc`)),
    // The relay sends one mail per person, so the archive gets its own copy. Nobody else sees this address.
    ...(toList.some((a) => a.toLowerCase() === ARCHIVE_BCC) || ccList.some((a) => a.toLowerCase() === ARCHIVE_BCC)
      ? []
      : [sendMailBestEffort(ARCHIVE_BCC, mail.subject, ...bodyOf(withRecipients(mail, toNames, ccNames, true)), `${label}-bcc`)]),
  ]);
  // The mail to the To person decides the outcome; a failed copy is only logged.
  const failed = results.find((r, i) => i < toList.length && !r.notified);
  return failed ?? { notified: true };
}
const bodyOf = (m: { text: string; html: string }): [string, string] => [m.text, m.html];

// A complaint was just filed: the Coordinator acts. Cc the later approvers.
export async function notifyFiled(admin: Admin, complaintId: string): Promise<NotifyOutcome> {
  try {
    const c = await loadComplaint(admin, complaintId);
    if (!c) return { notified: false, error: "Complaint not found." };
    const team = await coordinators(admin);
    // Level 1 is the filer's own reporting manager.
    const { data: m1 } = await admin.rpc("complaint_manager_at", { p_filer: c.filed_by, p_wanted: 1, p_branch: null });
    const l1Row = Array.isArray(m1) ? m1[0] : m1;
    const l1 = l1Row?.approver_id ? await people(admin, [l1Row.approver_id]) : [];

    // To: the Complaint Coordinator(s).
    const to = emailsOf(team);
    // Cc: the reporting manager (level 1) only.
    const cc = emailsOf(l1);
    const names = team.map((p) => p.name).filter(Boolean).join(", ") || "Coordinator";
    return await send(admin, to, cc, buildComplaintEmail(c, { kind: "coordinator", approverName: names }), "complaint-filed");
  } catch (err) {
    console.error("[complaint-filed] could not send:", err);
    return { notified: false, error: String((err as Error)?.message ?? err) };
  }
}

// The Coordinator approved: the reporting manager acts. Cc the filer and the level approver.
export async function notifyCoordinatorApproved(admin: Admin, complaintId: string, byName: string, remark: string | null): Promise<NotifyOutcome> {
  try {
    const c = await loadComplaint(admin, complaintId);
    if (!c) return { notified: false, error: "Complaint not found." };
    const manager = await people(admin, [c.current_approver_id]);
    const filer = await people(admin, [c.filed_by]);
    const level = await levelApprovers(admin, c);

    const to = emailsOf(manager);
    const cc = [...emailsOf(filer), ...emailsOf(level)];
    const mail = buildComplaintEmail(c, { kind: "manager", approverName: manager[0]?.name ?? c.current_approver_name ?? "Manager", previousName: byName, previousRemark: remark });
    return await send(admin, to, cc, mail, "complaint-coordinator-approved");
  } catch (err) {
    console.error("[complaint-coordinator-approved] could not send:", err);
    return { notified: false, error: String((err as Error)?.message ?? err) };
  }
}

// The accounts team closed it: tell everyone who took part.
export async function notifyClosed(admin: Admin, complaintId: string, byName: string, remark: string | null, cnNumber: string | null): Promise<NotifyOutcome> {
  try {
    const c = await loadComplaint(admin, complaintId);
    if (!c) return { notified: false, error: "Complaint not found." };
    const filer = await people(admin, [c.filed_by]);
    const team = await coordinators(admin);
    const { data: decided } = await admin.from("complaint_approval").select("stage, manager_level, approver_id").eq("complaint_id", c.id);
    const rows = (decided ?? []) as { stage: string; manager_level: number | null; approver_id: string }[];
    const deciders = await people(admin, rows.map((r) => r.approver_id));

    const to = emailsOf(filer);
    const cc: string[] = [...emailsOf(team), ...emailsOf(deciders)];
    const mail = buildComplaintEmail(c, { kind: "approved", byName, remark, cnNumber });
    return await send(admin, to, cc, mail, "complaint-closed");
  } catch (err) {
    console.error("[complaint-closed] could not send:", err);
    return { notified: false, error: String((err as Error)?.message ?? err) };
  }
}
