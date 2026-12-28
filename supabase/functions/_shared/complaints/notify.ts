// Who gets which complaint mail, and the sending.
//
// The relay cannot Cc, so each person gets their own mail with a To/Cc block on top (see send()).
//
// A mail goes out at every step. The person or team who must act next is in To. Everyone else on
// the complaint's route is in Cc: the filer, the Complaint Coordinators, the reporting manager (L1),
// the L2 / L3 / L4 approver(s) for the value, the factory team (band 4 only), the accounts team, and
// anyone who has already decided it. duro360@duroply.com gets every mail in Bcc (see send()).
//
//   filed             To: Complaint Coordinator(s)
//   PENDING_MANAGER   To: the reporting manager (L1)
//   PENDING_LEVEL     To: the L2 person, or every L3 / L4 approver
//   PENDING_FACTORY   To: the factory team
//   PENDING_ACCOUNTS  To: the accounts team
//   CLOSED            To: the filer
//   REJECTED          To: the filer
//
// Mail is best effort: a mail that fails never undoes a decision.

import { adminClient, canCcNatively, sendMailBestEffort } from "../credit/auth.ts";
import { type ComplaintMail, type ComplaintRow, buildComplaintEmail, withRecipients } from "./email.ts";

type Admin = ReturnType<typeof adminClient>;
export type NotifyOutcome = { notified: boolean; error?: string };

const COLUMNS =
  "id, complaint_no, origin, dealer_code, dealer_name, selling_branch, branch_name, customer_name, customer_mobile, invoice_no, invoice_date, lines, amount, installation_context, remarks, filed_by, filed_by_name, created_at, status, current_approver_id, current_approver_name, manager_level, requested_level";

type Person = { id: string; name: string | null; email: string | null };

async function loadComplaint(admin: Admin, id: string) {
  const { data } = await admin.from("complaints").select(COLUMNS).eq("id", id).maybeSingle();
  return data as (ComplaintRow & { filed_by: string; current_approver_id: string | null; requested_level: number | null }) | null;
}
type Complaint = NonNullable<Awaited<ReturnType<typeof loadComplaint>>>;

async function people(admin: Admin, ids: (string | null | undefined)[]): Promise<Person[]> {
  const list = [...new Set(ids.filter((i): i is string => Boolean(i)))];
  if (list.length === 0) return [];
  const { data } = await admin.from("profiles").select("id, name, email, status").in("id", list).eq("status", "ACTIVE");
  return (data ?? []) as Person[];
}

const emailsOf = (list: Person[]) => list.map((p) => p.email?.trim() ?? "").filter(Boolean);

async function team(admin: Admin, table: "complaint_coordinator_member" | "complaint_factory_member" | "complaint_accounts_member"): Promise<Person[]> {
  const { data } = await admin.from(table).select("profile_id");
  return await people(admin, (data ?? []).map((r: { profile_id: string }) => r.profile_id));
}

async function levelPool(admin: Admin, level: number): Promise<Person[]> {
  const { data } = await admin.from("complaint_route_level_member").select("profile_id").eq("level", `L${level}`).eq("is_active", true);
  return await people(admin, (data ?? []).map((r: { profile_id: string }) => r.profile_id));
}

// Everyone on the complaint's route for its current value (migration 20261223120000).
async function route(admin: Admin, c: Complaint) {
  const { data: m1 } = await admin.rpc("complaint_manager_at", { p_filer: c.filed_by, p_wanted: 1, p_branch: null });
  const first = Array.isArray(m1) ? m1[0] : m1;
  const { data: t } = await admin.rpc("complaint_level_target", { p_l1: first?.approver_id ?? null, p_amount: Number(c.amount), p_actor: null });
  const target = Array.isArray(t) ? t[0] : t;
  const { data: decided } = await admin.from("complaint_approval").select("approver_id").eq("complaint_id", c.id);

  const [filer, coordinators, l1, level, factory, accounts, deciders] = await Promise.all([
    people(admin, [c.filed_by]),
    team(admin, "complaint_coordinator_member"),
    people(admin, [first?.approver_id]),
    !target?.level ? Promise.resolve([]) : target.approver_id ? people(admin, [target.approver_id]) : levelPool(admin, target.level),
    target?.factory ? team(admin, "complaint_factory_member") : Promise.resolve([]),
    team(admin, "complaint_accounts_member"),
    people(admin, ((decided ?? []) as { approver_id: string }[]).map((r) => r.approver_id)),
  ]);
  return { filer, coordinators, l1, level, factory, accounts, everyone: [...filer, ...coordinators, ...l1, ...level, ...factory, ...accounts, ...deciders] };
}
type Route = Awaited<ReturnType<typeof route>>;

const namesOf = (list: Person[], fallback: string) => list.map((p) => p.name).filter(Boolean).join(", ") || fallback;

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

// One step's mail: To = who must act, Cc = everyone else on the route (send() drops To from Cc).
async function notifyStep(
  admin: Admin,
  complaintId: string,
  label: string,
  pick: (c: Complaint, r: Route) => Promise<{ to: Person[]; mail: ComplaintMail }>,
): Promise<NotifyOutcome> {
  try {
    const c = await loadComplaint(admin, complaintId);
    if (!c) return { notified: false, error: "Complaint not found." };
    const r = await route(admin, c);
    const { to, mail } = await pick(c, r);
    return await send(admin, emailsOf(to), emailsOf(r.everyone), buildComplaintEmail(c, mail), label);
  } catch (err) {
    console.error(`[${label}] could not send:`, err);
    return { notified: false, error: String((err as Error)?.message ?? err) };
  }
}

// A complaint was just filed: the Complaint Coordinator acts.
export async function notifyFiled(admin: Admin, complaintId: string): Promise<NotifyOutcome> {
  return await notifyStep(admin, complaintId, "complaint-filed", async (_c, r) => ({
    to: r.coordinators,
    mail: { kind: "coordinator", approverName: namesOf(r.coordinators, "Coordinator") },
  }));
}

export type Decision = {
  stage: "COORDINATOR" | "MANAGER" | "LEVEL" | "FACTORY" | "ACCOUNTS";
  decision: "APPROVED" | "REJECTED";
  status: string;
  actorName: string;
};

// Someone decided: mail whoever acts next, or the filer when it is closed or rejected.
export async function notifyDecision(admin: Admin, complaintId: string, d: Decision, remark: string | null, cnNumber: string | null): Promise<NotifyOutcome> {
  return await notifyStep(admin, complaintId, `complaint-${d.status.toLowerCase()}`, async (c, r) => {
    const by = d.actorName;
    switch (d.status) {
      case "REJECTED":
        return { to: r.filer, mail: { kind: "rejected", byName: by, stage: d.stage, reason: remark ?? "" } };
      case "CLOSED":
        return { to: r.filer, mail: { kind: "approved", byName: by, remark, cnNumber } };
      case "PENDING_MANAGER": {
        const to = await people(admin, [c.current_approver_id]);
        return { to, mail: { kind: "manager", approverName: namesOf(to, c.current_approver_name ?? "Manager"), previousName: by, previousRemark: remark } };
      }
      case "PENDING_LEVEL": {
        // L2 (or a named L3 / L4) is one person; otherwise every approver of the level.
        const to = c.current_approver_id
          ? await people(admin, [c.current_approver_id])
          : c.requested_level ? await levelPool(admin, c.requested_level) : [];
        return { to, mail: { kind: "level", approverName: namesOf(to, c.current_approver_name ?? "Approver"), previousName: by, previousRemark: remark } };
      }
      case "PENDING_FACTORY": {
        const to = await team(admin, "complaint_factory_member");
        return { to, mail: { kind: "factory", approverName: namesOf(to, "Factory team"), previousName: by, previousRemark: remark } };
      }
      case "PENDING_ACCOUNTS": {
        const to = await team(admin, "complaint_accounts_member");
        return { to, mail: { kind: "accounts", approverName: namesOf(to, "Accounts team"), previousName: by, previousRemark: remark } };
      }
      default:
        throw new Error(`No mail for status ${d.status}.`);
    }
  });
}
