// What "approve" does to a requisition. Shared by credit-process-requisition
// (the dashboard) and credit-approve-via-email (the email link), so the two
// can never decide a request differently.
//
//  - Temporary request: one approval decides it. Status becomes approved.
//  - Permanent request below its last level: the approval is recorded and the
//    request moves up to the next level. Status stays pending.
//  - Permanent request at its last level: status becomes approved.
//
// The caller has already checked that the actor may act (canActOn).

import { adminClient, createApprovalToken, sendMailBestEffort } from "./auth.ts";
import { buildApprovalEmail } from "./requisitionEmail.ts";
import { type Person } from "./permanentApprovers.ts";
import { type Attachment } from "./attachments.ts";
import { mailContext } from "./notify.ts";
import { sendApprovalCopies } from "./approverCopies.ts";
import { sendApprovalWhatsApp } from "./whatsapp.ts";

type Admin = ReturnType<typeof adminClient>;

export type ApprovableRequisition = {
  requisition_id: string;
  requester_employee_id: number;
  assigned_to_employee_id: number;
  status: string;
  approval_stage: number | null;
  total_levels: number | null;
  form_data: Record<string, unknown> | null;
};

export type ApprovalOutcome =
  | { ok: false; status: number; error: string }
  | { ok: true; outcome: "approved" }
  | { ok: true; outcome: "forwarded"; level: number; next: Person[] };

export const REQUISITION_COLUMNS =
  "requisition_id, requester_employee_id, assigned_to_employee_id, status, approval_stage, total_levels, form_data";

// The first level approver of a Permanent request may change the proposed
// credit limit and credit days as they approve. This checks the new values and
// returns what to merge into the form. The Requester's own figures are kept
// beside the new ones, once, so the change stays visible to every later reader.
// Returns null when nothing changed.
export function levelOneEdit(
  req: ApprovableRequisition,
  input: { limit?: unknown; days?: unknown },
  actorName: string,
): { ok: false; error: string } | { ok: true; patch: Record<string, unknown> | null } {
  if (req.form_data?.requestType !== "Permanent" || (req.approval_stage ?? 1) !== 1) return { ok: true, patch: null };
  if (input.limit === undefined && input.days === undefined) return { ok: true, patch: null };

  const form = req.form_data ?? {};
  const limit = Number(String(input.limit ?? "").replace(/,/g, "").trim() || NaN);
  const days = Number(String(input.days ?? "").replace(/,/g, "").trim() || NaN);
  if (!Number.isFinite(limit) || limit <= 0) return { ok: false, error: "Enter a proposed credit limit above zero." };
  if (!Number.isInteger(days) || days <= 0) return { ok: false, error: "Enter the proposed credit days as a whole number above zero." };

  const sameLimit = Number(String(form.tempCreditAmount ?? "").replace(/,/g, "")) === limit;
  const sameDays = Number(String(form.proposedCreditDays ?? "").replace(/,/g, "")) === days;
  if (sameLimit && sameDays) return { ok: true, patch: null };

  return {
    ok: true,
    patch: {
      tempCreditAmount: String(limit),
      proposedCreditDays: String(days),
      requestedCreditAmount: form.requestedCreditAmount ?? form.tempCreditAmount ?? "",
      requestedCreditDays: form.requestedCreditDays ?? form.proposedCreditDays ?? "",
      limitEditedByName: actorName,
    },
  };
}

export async function approveRequisition(
  admin: Admin,
  req: ApprovableRequisition,
  actorEmployeeId: number,
  remark: string,
  formPatch: Record<string, unknown> | null = null,
  attachments: Attachment[] = [],
): Promise<ApprovalOutcome> {
  // Written in the same update that moves or decides the request, so a failed
  // approval never leaves the figures changed.
  const formUpdate = formPatch ? { form_data: { ...(req.form_data ?? {}), ...formPatch } } : {};
  const now = new Date().toISOString();
  const stage = req.approval_stage ?? 1;
  const total = req.total_levels ?? 1;
  const isPermanent = req.form_data?.requestType === "Permanent";
  const open = ["pending", "referred"];

  // Below the last level: pass it up, do not decide it.
  if (isPermanent && stage < total) {
    const { data: members } = await admin.from("requisition_approver").select("approver_employee_id")
      .eq("requisition_id", req.requisition_id).eq("level", stage + 1);
    const ids = (members ?? []).map((m: { approver_employee_id: number }) => m.approver_employee_id);
    const { data: people } = ids.length
      ? await admin.from("employee_profile").select("employee_id, employee_name, email, is_active").in("employee_id", ids)
      : { data: [] };
    const next: Person[] = (people ?? [])
      .filter((p: { is_active: boolean }) => p.is_active)
      .map((p: { employee_id: number; employee_name: string; email: string | null }) => ({ id: p.employee_id, name: p.employee_name, email: p.email }));
    if (next.length === 0) {
      return { ok: false, status: 400, error: `Nobody active is left at level ${stage + 1}. Ask the administrator to change the approvers.` };
    }

    const { error: auditError } = await admin.from("requisition_first_approval").insert({
      requisition_id: req.requisition_id,
      level: stage,
      requester_employee_id: req.requester_employee_id,
      approved_by_employee_id: actorEmployeeId,
      remark: remark.slice(0, 1000),
      attachments,
    });
    if (auditError) return { ok: false, status: 500, error: auditError.message };

    // The level is part of the condition, so two clicks (or the dashboard and
    // the email link) cannot both move the same request.
    const { data: moved, error: moveError } = await admin.from("requisition")
      .update({ assigned_to_employee_id: next[0].id, approval_stage: stage + 1, status: "pending", updated_at: now, ...formUpdate })
      .eq("requisition_id", req.requisition_id).eq("approval_stage", stage).in("status", open)
      .select("requisition_id");
    if (moveError || !moved?.length) {
      await admin.from("requisition_first_approval").delete().eq("requisition_id", req.requisition_id).eq("level", stage);
      return moveError
        ? { ok: false, status: 500, error: moveError.message }
        : { ok: false, status: 409, error: "This requisition has already been actioned." };
    }
    return { ok: true, outcome: "forwarded", level: stage + 1, next };
  }

  // A Temporary request, or the last level of a Permanent one.
  const { data: decided, error: updateError } = await admin.from("requisition")
    .update({ status: "approved", updated_at: now, ...formUpdate })
    .eq("requisition_id", req.requisition_id).eq("approval_stage", stage).in("status", open)
    .select("requisition_id");
  if (updateError) return { ok: false, status: 500, error: updateError.message };
  if (!decided?.length) return { ok: false, status: 409, error: "This requisition has already been actioned." };

  const { error: insertError } = await admin.from("requisition_approval").insert({
    requisition_id: req.requisition_id,
    requester_employee_id: req.requester_employee_id,
    approved_by_employee_id: actorEmployeeId,
    remark: remark.slice(0, 1000),
    attachments,
  });
  if (insertError) return { ok: false, status: 500, error: insertError.message };
  return { ok: true, outcome: "approved" };
}

// Emails everyone at the next level that the request is now theirs. Best
// effort: the request is already on their dashboard, so a mail failure never
// undoes the approval.
export async function notifyNextLevel(
  admin: Admin,
  req: ApprovableRequisition,
  forwarded: Extract<ApprovalOutcome, { outcome: "forwarded" }>,
  lastApproverName: string,
  lastRemark: string,
  // Files the last approver put on their approval. They travel with the mail,
  // together with the files the requester sent with the request.
  lastFiles: Attachment[] = [],
) {
  const { data: requester } = await admin.from("employee_profile")
    .select("employee_name").eq("employee_id", req.requester_employee_id).maybeSingle();
  const total = req.total_levels ?? 1;
  const formFiles = Array.isArray(req.form_data?.attachments) ? (req.form_data!.attachments as Attachment[]) : [];
  // Every other approver of the request is copied, except the people this
  // mail is addressed to: they each get their own copy.
  const context = await mailContext(admin, req, null, [...formFiles, ...lastFiles], forwarded.next.map((p) => p.id));
  // The next level also gets the WhatsApp message with Approve / Reject
  // buttons. It is best effort: sendApprovalWhatsApp catches its own errors
  // and writes whatsapp_message_log, and it never changes the mail result.
  const { data: mobiles } = await admin.from("employee_profile")
    .select("employee_id, mobile_no").in("employee_id", forwarded.next.map((p) => p.id));
  const mobileOf = new Map<number, string | null>((mobiles ?? []).map((m: { employee_id: number; mobile_no: string | null }) => [m.employee_id, m.mobile_no]));
  const whatsappSends = Promise.all(forwarded.next.map((person) => sendApprovalWhatsApp(admin, {
    requisitionId: req.requisition_id,
    approverEmployeeId: person.id,
    approverName: person.name,
    approverMobile: mobileOf.get(person.id) ?? null,
    formData: req.form_data ?? {},
  })));
  const results = await Promise.all(forwarded.next.map(async (person) => {
    try {
      const token = await createApprovalToken({ requisitionId: req.requisition_id, approverEmployeeId: person.id });
      const previous = { previousApproverName: lastApproverName, previousRemark: lastRemark, level: forwarded.level, totalLevels: total };
      const built = buildApprovalEmail(
        req.form_data ?? {}, requester?.employee_name ?? "", person.name, token,
        previous,
        context.extra,
      );
      // View-only copies for this approver, if any (see approverCopies.ts).
      const [outcome] = await Promise.all([
        sendMailBestEffort(person.email, built.subject, built.text, built.html, "approve:next-level", { cc: context.cc, attachments: context.files }),
        sendApprovalCopies({
          approverEmail: person.email,
          approverName: person.name,
          requesterName: requester?.employee_name ?? "",
          form: req.form_data ?? {},
          previous,
          extra: context.extra,
          attachments: context.files,
          logLabel: "approve:next-level",
        }),
      ]);
      return outcome;
    } catch (err) {
      console.error("[approve] could not prepare the next level email:", err);
      return { notified: false, error: String((err as Error)?.message ?? err) };
    }
  }));
  await whatsappSends;
  return {
    notified: results.some((r) => r.notified),
    error: results.find((r) => r.error)?.error,
  };
}
