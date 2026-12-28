import { authenticatedUser, serveWithCors, adminClient, json, createApprovalToken, isMailConfigured, sendMail } from "../_shared/credit/auth.ts";
import { buildApprovalEmail } from "../_shared/credit/requisitionEmail.ts";
import { requesterDealerAccess } from "../_shared/credit/dealerAccess.ts";
import { permanentInsight } from "../_shared/credit/permanentInsight.ts";
import { moveDraftAttachments } from "../_shared/credit/attachments.ts";
import { type Level, checkLevels, loadLevels, snapshotLevels } from "../_shared/credit/permanentApprovers.ts";
import { loadMailFiles } from "../_shared/credit/notify.ts";
import { sendApprovalWhatsApp } from "../_shared/credit/whatsapp.ts";
import { type EmailExtra } from "../_shared/credit/requisitionEmail.ts";
import { type MailExtra } from "../_shared/credit/auth.ts";
import { sendApprovalCopies } from "../_shared/credit/approverCopies.ts";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request); if (!caller) return json({ error: "Unauthorized" }, 401);
  const body = await request.json();
  if (!body.formData || typeof body.formData !== "object") return json({ error: "Invalid requisition data." }, 400);
  const admin = adminClient();
  const { data: requester } = await admin.from("employee_profile").select("employee_id, employee_name, role_id, is_active").eq("auth_user_id", caller.id).maybeSingle();
  if (!requester?.is_active) return json({ error: "Your employee profile is inactive." }, 403);
  const { data: requesterRole } = await admin.from("mst_role").select("role_name").eq("role_id", requester.role_id).maybeSingle();
  if (requesterRole?.role_name !== "Requester") return json({ error: "Only requesters can submit requisitions." }, 403);
  if (!["Temporary", "Permanent"].includes(body.formData.requestType)) return json({ error: "Choose whether this is a Temporary or Permanent request." }, 400);

  // Edit mode: body.requisitionId names a request this requester already sent.
  // It can be changed only until an approver acts on it: still pending, and at
  // the first approval level (a Permanent request moves to level 2 on the first
  // approval). The type and the dealer cannot change, so the routing checks and
  // the dealer access checks below stay valid.
  let existing: { requisition_id: string; status: string; approval_stage: number | null; form_data: Record<string, unknown> | null } | null = null;
  if (body.requisitionId !== undefined && body.requisitionId !== null) {
    const { data: found } = await admin.from("requisition").select("requisition_id, status, approval_stage, form_data")
      .eq("requisition_id", String(body.requisitionId)).eq("requester_employee_id", requester.employee_id).maybeSingle();
    if (!found) return json({ error: "Request not found." }, 404);
    if (found.status !== "pending" || (found.approval_stage ?? 1) !== 1) return json({ error: "This request can no longer be edited. An approver has already acted on it." }, 409);
    if (body.formData.requestType !== found.form_data?.requestType) return json({ error: "The request type cannot be changed." }, 400);
    if (String(body.formData.dealerCode ?? "").trim() !== String(found.form_data?.dealerCode ?? "").trim()) return json({ error: "The dealer cannot be changed." }, 400);
    existing = found;
  }
  const proposedLimit = Number(String(body.formData.tempCreditAmount).replace(/,/g, ""));
  if (!Number.isFinite(proposedLimit) || proposedLimit <= 0) return json({ error: "Enter a valid proposed credit limit." }, 400);
  // The approver is chosen by the dealer's Assigned limit, not by the proposed one.
  const assignedLimit = Number(String(body.formData.assignedLimit ?? "").replace(/,/g, ""));
  const isPermanent = body.formData.requestType === "Permanent";
  let formData = body.formData as Record<string, unknown>;

  // Temporary: one approver, picked by the requester's amount rules.
  // Permanent: no amounts. The request goes through the levels a Super Admin
  // set, and the people at level 1 are told first.
  let levels: Level[] = [];
  let approvers: { employee_id: number; employee_name: string; email: string | null; mobile_no?: string | null }[] = [];
  let twoApprovers = false;
  if (isPermanent) {
    try { levels = await loadLevels(admin); } catch (err) {
      console.error("[submit-requisition] permanent levels:", err);
      return json({ error: "Could not load the Permanent approval levels." }, 500);
    }
    const problem = await checkLevels(admin, levels);
    if (problem) return json({ error: `A Permanent request cannot be sent. ${problem} Please contact the administrator.` }, 400);
    const { data: people } = await admin.from("employee_profile").select("employee_id, employee_name, email, mobile_no").in("employee_id", levels[0].approverIds);
    approvers = people ?? [];

    const days = Number(String(formData.averagePaymentDays ?? "").replace(/,/g, ""));
    // Cheque bounce count is optional. When it is given it must be a whole number.
    const bounceText = String(formData.chequeBounceCount ?? "").replace(/,/g, "").trim();
    const bounces = bounceText === "" ? 0 : Number(bounceText);
    const creditDays = Number(String(formData.proposedCreditDays ?? "").replace(/,/g, "").trim() || NaN);
    if (!Number.isInteger(creditDays) || creditDays <= 0) return json({ error: "Enter the proposed credit days as a whole number above zero." }, 400);
    if (!Number.isFinite(days) || days < 0) return json({ error: "Enter a valid average actual payment days." }, 400);
    if (!Number.isInteger(bounces) || bounces < 0) return json({ error: "Enter the cheque bounce count as a whole number." }, 400);

    // The last revision date and the Temporary unlock counts are worked out
    // here, from this portal's own records, not taken from the browser.
    const customerCode = String(formData.dealerCode ?? "").trim();
    const denied = await requesterDealerAccess(admin, requester.employee_id, customerCode);
    if (denied) return json({ error: denied.error }, denied.status);
    try {
      const insight = await permanentInsight(admin, customerCode);
      formData = { ...formData, lastRevisionDate: insight.lastRevision.date, temporaryUnlocks: insight.temporaryUnlocks };
    } catch (err) {
      console.error("[submit-requisition] permanent insight failed:", err);
      return json({ error: "Could not work out the Temporary unlock counts for this dealer. Please try again." }, 500);
    }
  } else {
    if (!Number.isFinite(assignedLimit) || assignedLimit < 0) return json({ error: "Enter a valid assigned limit." }, 400);
    // Assigned days is the second routing test. Rules without a days test ignore it.
    const assignedDays = Number(String(formData.assignedDays ?? "").replace(/,/g, "").trim() || NaN);
    const passes = (operator: string, value: number, low: unknown, high: unknown) => {
      const lo = Number(low);
      return (operator === "<" && value < lo) || (operator === "<=" && value <= lo) || (operator === ">" && value > lo) || (operator === ">=" && value >= lo) || (operator === "between" && value >= lo && value <= Number(high));
    };
    const { data: rules, error: rulesError } = await admin.from("requester_approval_rule").select("requester_approval_rule_id, condition_operator, amount_min, amount_max, days_operator, days_min, days_max, amount_days_join, approver_employee_id, second_approver_employee_id, priority").eq("requester_employee_id", requester.employee_id).eq("is_active", true).order("priority");
    if (rulesError) return json({ error: "Could not load approval routing." }, 500);
    // A rule that names dealers is for those dealers only, and has no amount
    // test. A rule with no dealers is an amount rule for every other dealer.
    const ruleIds = (rules ?? []).map((rule) => rule.requester_approval_rule_id);
    const { data: ruleDealerRows, error: ruleDealerError } = ruleIds.length
      ? await admin.from("requester_approval_rule_dealer").select("requester_approval_rule_id, dealer_code").in("requester_approval_rule_id", ruleIds)
      : { data: [], error: null };
    if (ruleDealerError) return json({ error: "Could not load approval routing." }, 500);
    const dealersByRule = new Map<number, Set<string>>();
    for (const row of ruleDealerRows ?? []) {
      const set = dealersByRule.get(row.requester_approval_rule_id) ?? new Set<string>();
      set.add(String(row.dealer_code).trim());
      dealersByRule.set(row.requester_approval_rule_id, set);
    }
    const requestDealerCode = String(formData.dealerCode ?? "").trim();
    const matchedRule = (rules ?? []).find((rule) => {
      const ruleDealers = dealersByRule.get(rule.requester_approval_rule_id);
      if (ruleDealers?.size) return ruleDealers.has(requestDealerCode);
      const amountOk = passes(rule.condition_operator, assignedLimit, rule.amount_min, rule.amount_max);
      // No days test on the rule: the amount alone decides, as before.
      if (!rule.days_operator) return amountOk;
      const daysOk = passes(rule.days_operator, assignedDays, rule.days_min, rule.days_max);
      return rule.amount_days_join === "OR" ? amountOk || daysOk : amountOk && daysOk;
    });
    if (!matchedRule) return json({ error: "No approval rule matches this assigned limit and assigned days. Please contact the administrator." }, 400);
    // A rule has one approver, or two. Either of two can decide the request.
    const ruleApproverIds = [matchedRule.approver_employee_id, matchedRule.second_approver_employee_id].filter((id): id is number => id !== null && id !== undefined);
    const { data: found } = await admin.from("employee_profile").select("employee_id, employee_name, email, mobile_no, role_id, is_active").in("employee_id", ruleApproverIds);
    const { data: approverRole } = await admin.from("mst_role").select("role_id, is_active").eq("role_name", "Approver").maybeSingle();
    if (!approverRole?.is_active || found?.length !== ruleApproverIds.length || found.some((p) => !p.is_active || p.role_id !== approverRole.role_id)) return json({ error: "Selected approver is invalid." }, 400);
    approvers = ruleApproverIds.map((id) => found.find((p) => p.employee_id === id)!);
    twoApprovers = approvers.length > 1;
  }

  let requisitionId: string;
  if (existing) {
    // Edit. Files already on the request stay; new ones are added. Whatever the
    // browser sends as attachments inside formData is ignored.
    requisitionId = existing.requisition_id;
    const editedAt = new Date().toISOString();
    const keptFiles = Array.isArray(existing.form_data?.attachments) ? (existing.form_data!.attachments as unknown[]) : [];
    let addedFiles: unknown[] = [];
    if (Array.isArray(body.attachments) && body.attachments.length) {
      const files = await moveDraftAttachments(admin, requester.employee_id, requisitionId, body.attachments);
      if (!files.ok) return json({ error: files.error }, 400);
      addedFiles = files.list;
    }
    formData = { ...formData, attachments: [...keptFiles, ...addedFiles], editedAt, editCount: Number(existing.form_data?.editCount ?? 0) + 1 };

    // The status and stage are part of the condition, so an approval that lands
    // at the same moment wins and the edit is refused.
    const { data: updated, error: updateError } = await admin.from("requisition").update({
      assigned_to_employee_id: approvers[0].employee_id,
      form_data: formData,
      approval_stage: 1,
      total_levels: isPermanent ? levels.length : 1,
      updated_at: editedAt,
    }).eq("requisition_id", requisitionId).eq("status", "pending").eq("approval_stage", 1).select("requisition_id");
    if (updateError) return json({ error: updateError.message }, 500);
    if (!updated?.length) return json({ error: "This request can no longer be edited. An approver has already acted on it." }, 409);

    // The approvers are chosen again from the edited figures.
    await admin.from("requisition_approver").delete().eq("requisition_id", requisitionId);
    if (isPermanent || twoApprovers) {
      const snapshotError = await snapshotLevels(admin, requisitionId, isPermanent ? levels : [{ level: 1, approverIds: approvers.map((a) => a.employee_id) }]);
      if (snapshotError) return json({ error: snapshotError }, 500);
    }
  } else {
    const { data, error } = await admin.from("requisition").insert({
      requester_employee_id: requester.employee_id,
      assigned_to_employee_id: approvers[0].employee_id,
      form_data: formData,
      approval_stage: 1,
      total_levels: isPermanent ? levels.length : 1,
    }).select("requisition_id").single();
    if (error) return json({ error: error.message }, 500);
    requisitionId = data.requisition_id;

    // A Permanent request keeps the approvers it was sent with, so a later change
    // to the levels does not reach it. A Temporary request with two approvers
    // keeps them the same way, as level 1.
    if (isPermanent || twoApprovers) {
      const snapshotError = await snapshotLevels(admin, requisitionId, isPermanent ? levels : [{ level: 1, approverIds: approvers.map((a) => a.employee_id) }]);
      if (snapshotError) {
        await admin.from("requisition").delete().eq("requisition_id", requisitionId);
        return json({ error: snapshotError }, 500);
      }
    }

    // Files chosen on the form move into this request's own folder, and the
    // request keeps them in its form data.
    if (Array.isArray(body.attachments) && body.attachments.length) {
      const files = await moveDraftAttachments(admin, requester.employee_id, requisitionId, body.attachments);
      if (!files.ok) {
        await admin.from("requisition_approver").delete().eq("requisition_id", requisitionId);
        await admin.from("requisition").delete().eq("requisition_id", requisitionId);
        return json({ error: files.error }, 400);
      }
      formData = { ...formData, attachments: files.list };
      const { error: saveError } = await admin.from("requisition").update({ form_data: formData }).eq("requisition_id", requisitionId);
      if (saveError) return json({ error: saveError.message }, 500);
    }
  }

  // The requisition is saved and already on the approvers' dashboards by now.
  // Email is a second, best-effort channel on top of that, so nothing below is
  // allowed to fail the submit the requester just made.
  //
  // Each mail names every approver of the request (both of a two-approver
  // Temporary rule, or every level of a Permanent request) and carries the
  // files the requester attached.
  let extra: EmailExtra = { edited: Boolean(existing) };
  let mailExtra: MailExtra = {};
  try {
    let approverNames = approvers.map((a) => a.employee_name);
    if (isPermanent) {
      const ids = levels.flatMap((l) => l.approverIds);
      const { data: people } = await admin.from("employee_profile").select("employee_id, employee_name").in("employee_id", ids);
      const nameOf = new Map((people ?? []).map((p) => [p.employee_id, p.employee_name]));
      approverNames = levels.flatMap((l) => l.approverIds.map((id) => `Level ${l.level}: ${nameOf.get(id) ?? id}`));
    }
    const files = await loadMailFiles(admin, Array.isArray(formData.attachments) ? (formData.attachments as { path: string; name: string; size: number; type: string }[]) : []);
    extra = { approverNames, attachments: files.attached, skipped: files.skipped, edited: Boolean(existing) };
    mailExtra = { attachments: files.files };
  } catch (err) {
    console.error("[submit-requisition] could not prepare mail attachments:", err);
  }
  // Some approvers have people who get a view-only copy of their mail (see
  // approverCopies.ts). The copies go out beside the approver's own mail and
  // never change the result reported to the requester.
  const [mails] = await Promise.all([
    Promise.all(approvers.map((approver) => notifyApprover({
      requisitionId,
      approverEmployeeId: approver.employee_id,
      approverName: approver.employee_name,
      approverEmail: approver.email,
      requesterName: requester.employee_name,
      formData,
      extra,
      mailExtra,
    }))),
    Promise.all(approvers.map((approver) => sendApprovalCopies({
      approverEmail: approver.email,
      approverName: approver.employee_name,
      requesterName: requester.employee_name,
      form: formData,
      extra,
      attachments: mailExtra.attachments,
      logLabel: "submit-requisition",
    }))),
  ]);
  const mail: MailOutcome = {
    approverNotified: mails.some((m) => m.approverNotified),
    emailPending: mails.some((m) => m.emailPending),
    emailError: mails.find((m) => m.emailError)?.emailError,
  };

  // WhatsApp is the third channel. Temporary and Permanent requests each have
  // their own template; for a Permanent request only level 1 is messaged here,
  // and each next level is messaged when the level before approves (see
  // notifyNextLevel in decision.ts). It never fails the submit:
  // sendApprovalWhatsApp catches its own errors and writes whatsapp_message_log.
  let whatsapp: { whatsappNotified: boolean; whatsappError?: string } | Record<string, never> = {};
  // An edit emails the approvers again but sends no new WhatsApp message.
  if (!existing) {
    const results = await Promise.all(approvers.map((approver) => sendApprovalWhatsApp(admin, {
      requisitionId,
      approverEmployeeId: approver.employee_id,
      approverName: approver.employee_name,
      approverMobile: approver.mobile_no ?? null,
      formData,
    })));
    whatsapp = { whatsappNotified: results.some((r) => r.sent), whatsappError: results.find((r) => r.error)?.error };
  }

  return json({ requisitionId, edited: Boolean(existing), assignedToName: approvers.map((a) => a.employee_name).join(", "), ...mail, ...whatsapp }, existing ? 200 : 201);
});

type MailOutcome = { approverNotified: boolean; emailPending?: boolean; emailError?: string };

async function notifyApprover(input: {
  requisitionId: string;
  approverEmployeeId: number;
  approverName: string;
  approverEmail: string | null;
  requesterName: string;
  formData: Record<string, unknown>;
  extra: EmailExtra;
  mailExtra: MailExtra;
}): Promise<MailOutcome> {
  try {
    if (!input.approverEmail?.trim()) {
      console.warn("[submit-requisition] approver has no email on file", { approverEmployeeId: input.approverEmployeeId });
      return { approverNotified: false, emailError: "The approver has no email address on file." };
    }
    if (!isMailConfigured()) {
      console.warn("[submit-requisition] SMTP secrets are not set — approval email skipped");
      return { approverNotified: false, emailError: "SMTP is not configured on this project." };
    }

    const token = await createApprovalToken({
      requisitionId: input.requisitionId,
      approverEmployeeId: input.approverEmployeeId,
    });
    const message = buildApprovalEmail(input.formData, input.requesterName, input.approverName, token, undefined, input.extra);
    const send = sendMail(input.approverEmail.trim(), message.subject, message.text, message.html, input.mailExtra);

    // Race the send against a short deadline. A raw SMTP conversation is about
    // ten round trips over a fresh TLS connection, so it is sometimes slower
    // than a requester should have to wait — but when it fails, it usually
    // fails fast, and reporting that failure straight back beats leaving it to
    // be discovered later in the function logs.
    const settled = await Promise.race([
      send.then(() => ({ sent: true as const })).catch((err) => ({ failed: String(err?.message ?? err) })),
      new Promise<{ slow: true }>((resolve) => setTimeout(() => resolve({ slow: true }), 4000)),
    ]);

    if ("sent" in settled) {
      console.log("[submit-requisition] approval email sent", { requisitionId: input.requisitionId });
      return { approverNotified: true };
    }

    if ("failed" in settled) {
      console.error("[submit-requisition] approval email failed:", settled.failed, { requisitionId: input.requisitionId });
      return { approverNotified: false, emailError: settled.failed };
    }

    // Still going. Let it finish in the background rather than be killed with
    // the isolate, and tell the caller it is on its way.
    const background = send
      .then(() => console.log("[submit-requisition] approval email sent (background)", { requisitionId: input.requisitionId }))
      .catch((err) => console.error("[submit-requisition] approval email failed (background):", err, { requisitionId: input.requisitionId }));
    // @ts-ignore — EdgeRuntime is a Supabase runtime global, not in Deno's lib.
    if (typeof EdgeRuntime !== "undefined" && EdgeRuntime?.waitUntil) {
      // @ts-ignore — see above
      EdgeRuntime.waitUntil(background);
    }
    return { approverNotified: true, emailPending: true };
  } catch (err) {
    console.error("[submit-requisition] could not prepare approval email:", err);
    return { approverNotified: false, emailError: String((err as Error)?.message ?? err) };
  }
}
