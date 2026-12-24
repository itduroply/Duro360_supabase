// Complaint approvals: the decisions and the settings.
//
// The rules live in the database (see migration 20261128120000):
// complaint_set_route() sends a filed complaint to the Complaint Coordinator,
// and complaint_decide() records every decision and moves the complaint on:
//   Coordinator -> reporting manager (adds remarks; may change the complaint value)
//   -> by the band for the value (migration 20261223120000):
//        band L2: L2 (L1's own manager)        band L3: any one L3 approver
//        band L4: factory team, then any one L4 approver
//   -> accounts team (CN copy, then the complaint is closed).
// This function checks who is calling and calls those. It sends three mails (_shared/complaints/notify.ts):
//   filed -> Coordinator (Cc later approvers); Coordinator approves -> reporting manager
//   (Cc filer and level approver); accounts closes -> filer (Cc everyone who took part).
//
// Actions (POST { action, payload }):
//   notify_filed  { complaintNo }  returns who a complaint just filed by the caller waits on. No mail.
//   decide        { complaintId, decision: APPROVED | REJECTED, reason, version,
//                   criteria (optional, level 1 only: rejection criteria codes, which force a rejection),
//                   amount (optional: the approver's changed complaint value),
//                   cnPath and cnNumber (accounts) }
//   settings      Super Admin: approval bands, accounts team, factory team, Complaint Coordinators,
//                 L3 and L4 approvers.
//   save_settings Super Admin: { bands: [{minAmount, maxAmount, managerLevel (2, 3 or 4)}],
//                 memberIds: [profile id], coordinatorIds: [profile id], factoryIds: [profile id],
//                 level3Ids: [profile id], level4Ids: [profile id] }

import { adminClient, authenticatedUser, json, serveWithCors } from "../_shared/credit/auth.ts";
import { notifyClosed, notifyCoordinatorApproved, notifyFiled } from "../_shared/complaints/notify.ts";

type Admin = ReturnType<typeof adminClient>;
type TeamTable = "complaint_accounts_member" | "complaint_coordinator_member" | "complaint_factory_member";

const COMPLAINT_COLUMNS =
  "id, complaint_no, origin, dealer_code, dealer_name, selling_branch, branch_name, customer_name, customer_mobile, invoice_no, invoice_date, lines, amount, installation_context, remarks, filed_by, filed_by_name, created_at, status, current_approver_id, current_approver_name, manager_level, requested_level";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Unauthorized" }, 401);
  const admin = adminClient();

  let body: { action?: string; payload?: Record<string, unknown> };
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid request." }, 400);
  }
  const action = body.action ?? "";
  const payload = body.payload ?? {};

  const { data: me } = await admin.from("profiles").select("id, name, email, role, status").eq("id", caller.id).maybeSingle();
  if (!me || me.status !== "ACTIVE") return json({ error: "Your profile is not active." }, 403);
  const isSuperAdmin = me.role === "SUPERADMIN";

  try {
    switch (action) {
      case "notify_filed": {
        const complaintNo = String(payload.complaintNo ?? "").trim();
        if (!complaintNo) return json({ error: "complaintNo is required." }, 400);
        const { data: c } = await admin.from("complaints").select(COMPLAINT_COLUMNS).eq("complaint_no", complaintNo).maybeSingle();
        if (!c) return json({ error: "Complaint not found." }, 404);
        if (c.filed_by !== me.id && !isSuperAdmin) return json({ error: "This complaint was not filed by you." }, 403);
        // Filed: mail the Complaint Coordinator, copying the later approvers. Only while it still
        // waits on the Coordinator, so a repeat call cannot mail it again.
        const mail = c.status === "PENDING_COORDINATOR" ? await notifyFiled(admin, c.id) : null;
        return json({
          mail,
          status: c.status,
          waitingOn: c.current_approver_name,
          managerLevel: c.manager_level,
          requestedLevel: c.requested_level,
        });
      }

      case "decide": {
        const complaintId = String(payload.complaintId ?? "").trim();
        const decision = payload.decision === "APPROVED" || payload.decision === "REJECTED" ? payload.decision : null;
        const reason = typeof payload.reason === "string" ? payload.reason.trim() : "";
        if (!complaintId || !decision) return json({ error: "Choose approve or reject." }, 400);
        if (!reason) {
          return json({ error: decision === "REJECTED" ? "A reason is needed to reject a complaint." : "A remark is needed to approve a complaint." }, 400);
        }
        // The changed complaint value (any approver) and the CN copy (accounts)
        // are checked again in the database.
        const amount = payload.amount === undefined || payload.amount === null || payload.amount === ""
          ? null
          : Number(String(payload.amount).replace(/,/g, ""));
        if (amount !== null && !Number.isFinite(amount)) return json({ error: "Enter the complaint value as a number." }, 400);
        const criteria = Array.isArray(payload.criteria) ? (payload.criteria as unknown[]).map(String) : null;
        const cnPath = typeof payload.cnPath === "string" && payload.cnPath.trim() ? payload.cnPath.trim() : null;
        const cnNumber = typeof payload.cnNumber === "string" && payload.cnNumber.trim() ? payload.cnNumber.trim().slice(0, 100) : null;
        const cnDate = typeof payload.cnDate === "string" && /^\d{4}-\d{2}-\d{2}$/.test(payload.cnDate.trim()) ? payload.cnDate.trim() : null;
        const cnValueRaw = payload.cnValue === undefined || payload.cnValue === null || payload.cnValue === "" ? null : Number(String(payload.cnValue).replace(/,/g, ""));
        if (cnValueRaw !== null && (!Number.isFinite(cnValueRaw) || cnValueRaw < 0)) return json({ error: "Enter the CN value as a number." }, 400);
        const cnValue = cnValueRaw;
        // The factory team's attachment must sit in this complaint's folder as factory-<name>.
        const factoryFilePath = typeof payload.factoryFilePath === "string" && payload.factoryFilePath.startsWith(`${complaintId}/factory-`) && !payload.factoryFilePath.slice(complaintId.length + 1).includes("/")
          ? payload.factoryFilePath
          : null;

        const { data: result, error } = await admin.rpc("complaint_decide", {
          p_actor: me.id, p_complaint: complaintId, p_decision: decision, p_reason: reason || null,
          // The version the approver saw. A complaint edited since is refused.
          p_version: Number.isInteger(payload.version) ? payload.version : null,
          p_amount: amount, p_cn_path: cnPath, p_cn_number: cnNumber, p_criteria: criteria && criteria.length ? criteria : null,
        });
        if (error) return json({ error: error.message }, 400);

        // The factory team's attached file, saved once the factory approval went through.
        if (factoryFilePath && decision === "APPROVED" && result.stage === "FACTORY") {
          await admin.from("complaints").update({ factory_file_path: factoryFilePath }).eq("id", complaintId);
        }

        // The accounts team's CN date and CN value, saved once the complaint is closed.
        if (result.status === "CLOSED" && result.decision === "APPROVED" && (cnDate || cnValue !== null)) {
          await admin.from("complaints").update({ cn_date: cnDate, cn_value: cnValue }).eq("id", complaintId);
        }

        // Mails: the Coordinator approved -> the reporting manager; accounts closed it -> everyone.
        // Best effort: a mail that fails never undoes the decision.
        let mail = null;
        if (decision === "APPROVED" && result.stage === "COORDINATOR" && result.status === "PENDING_MANAGER") {
          mail = await notifyCoordinatorApproved(admin, complaintId, result.actorName, reason);
        } else if (result.status === "CLOSED" && result.decision === "APPROVED") {
          mail = await notifyClosed(admin, complaintId, result.actorName, reason, cnNumber);
        }

        // L2 is one person; L3 / L4 read like "L3 (Dippaman Samanta, Jayanth R)".
        let nextName = "";
        if (result.status === "PENDING_LEVEL") {
          const { data: next } = await admin.from("complaints").select("current_approver_name").eq("id", complaintId).maybeSingle();
          nextName = next?.current_approver_name ?? "";
        }
        const message = result.status === "PENDING_MANAGER"
          ? "Review completed. The complaint now goes to the reporting manager."
          : result.status === "PENDING_LEVEL"
            ? `Approved. The complaint now goes to ${nextName || "the next approver"}.`
            : result.status === "PENDING_FACTORY"
              ? "Approved. The complaint now goes to the factory team."
              : result.status === "PENDING_ACCOUNTS"
                ? "Approved. The complaint now goes to the accounts team."
                : result.status === "CLOSED"
                  ? "CN copy saved. The complaint is closed."
                  : "Complaint rejected. The filer has been told the reason.";
        return json({ message, status: result.status, mail });
      }

      case "settings": {
        if (!isSuperAdmin) return json({ error: "Only a Super Admin can view the approval settings." }, 403);
        const [{ data: bands }, members, coordinators, factory, level3, level4] = await Promise.all([
          admin.from("complaint_approval_band").select("id, min_amount, max_amount, manager_level, is_active").eq("is_active", true).order("min_amount"),
          teamMembersWithCodes(admin, "complaint_accounts_member"),
          teamMembersWithCodes(admin, "complaint_coordinator_member"),
          teamMembersWithCodes(admin, "complaint_factory_member"),
          levelMembers(admin, "L3"),
          levelMembers(admin, "L4"),
        ]);
        return json({
          bands: (bands ?? []).map((b) => ({ id: b.id, minAmount: Number(b.min_amount), maxAmount: b.max_amount === null ? null : Number(b.max_amount), managerLevel: b.manager_level })),
          members,
          coordinators,
          factory,
          level3,
          level4,
        });
      }

      case "save_settings": {
        if (!isSuperAdmin) return json({ error: "Only a Super Admin can change the approval settings." }, 403);
        const bands = Array.isArray(payload.bands) ? (payload.bands as Record<string, unknown>[]) : null;
        const memberIds = Array.isArray(payload.memberIds) ? (payload.memberIds as unknown[]).map(String) : null;
        const coordinatorIds = Array.isArray(payload.coordinatorIds) ? (payload.coordinatorIds as unknown[]).map(String) : null;
        const factoryIds = Array.isArray(payload.factoryIds) ? (payload.factoryIds as unknown[]).map(String) : null;
        const level3Ids = Array.isArray(payload.level3Ids) ? (payload.level3Ids as unknown[]).map(String) : null;
        const level4Ids = Array.isArray(payload.level4Ids) ? (payload.level4Ids as unknown[]).map(String) : null;

        if (bands) {
          const clean = bands.map((b, i) => {
            const min = Number(String(b.minAmount ?? "").replace(/,/g, ""));
            const maxText = String(b.maxAmount ?? "").replace(/,/g, "").trim();
            const max = maxText === "" ? null : Number(maxText);
            const level = Number(b.managerLevel);
            if (!Number.isFinite(min) || min < 0) throw new Error(`Band ${i + 1}: enter a valid from amount.`);
            if (max !== null && (!Number.isFinite(max) || max < min)) throw new Error(`Band ${i + 1}: the to amount must be above the from amount, or empty for no limit.`);
            if (![2, 3, 4].includes(level)) throw new Error(`Band ${i + 1}: choose L2, L3 or L4 as the approver.`);
            return { min_amount: min, max_amount: max, manager_level: level };
          });
          if (clean.length === 0) throw new Error("Keep at least one band.");
          // Old bands are closed, not deleted, so a filed complaint keeps its history.
          const { error: closeError } = await admin.from("complaint_approval_band").update({ is_active: false, updated_at: new Date().toISOString() }).eq("is_active", true);
          if (closeError) throw closeError;
          const { error: insertError } = await admin.from("complaint_approval_band").insert(clean);
          if (insertError) throw insertError;
        }

        const saveTeam = async (ids: string[] | null, table: TeamTable, label: string) => {
          if (!ids) return;
          const { data: people } = ids.length ? await admin.from("profiles").select("id, role, employee_id").in("id", ids) : { data: [] };
          const valid = new Set((people ?? []).filter((p) => p.role === "ADMIN" || p.role === "SUPERADMIN").map((p) => p.id));
          if (ids.some((id) => !valid.has(id))) throw new Error(`Every ${label} must be an Admin or Employee login.`);
          const { error: clearError } = await admin.from(table).delete().neq("profile_id", "00000000-0000-0000-0000-000000000000");
          if (clearError) throw clearError;
          if (ids.length) {
            const { error: addError } = await admin.from(table).insert(ids.map((profile_id) => ({ profile_id })));
            if (addError) throw addError;
          }
        };
        await saveTeam(memberIds, "complaint_accounts_member", "accounts team member");
        await saveTeam(coordinatorIds, "complaint_coordinator_member", "Complaint Coordinator");
        await saveTeam(factoryIds, "complaint_factory_member", "factory team member");

        // L3 / L4 approvers: the rows of one level are replaced.
        const saveLevel = async (ids: string[] | null, level: "L3" | "L4") => {
          if (!ids) return;
          const { data: people } = ids.length ? await admin.from("profiles").select("id, role").in("id", ids) : { data: [] };
          const valid = new Set((people ?? []).filter((p) => p.role === "ADMIN" || p.role === "SUPERADMIN").map((p) => p.id));
          if (ids.some((id) => !valid.has(id))) throw new Error(`Every ${level} approver must be an Admin or Employee login.`);
          const { error: clearError } = await admin.from("complaint_route_level_member").delete().eq("level", level);
          if (clearError) throw clearError;
          if (ids.length) {
            const { error: addError } = await admin.from("complaint_route_level_member").insert(ids.map((profile_id) => ({ level, profile_id })));
            if (addError) throw addError;
          }
        };
        await saveLevel(level3Ids, "L3");
        await saveLevel(level4Ids, "L4");
        return json({ message: "Approval settings saved." });
      }

      default:
        return json({ error: "Unknown action." }, 400);
    }
  } catch (err) {
    console.error(`[complaint-approvals:${action}]`, err);
    return json({ error: (err as Error)?.message || "Unexpected error." }, 400);
  }
});

async function teamMembersWithCodes(admin: Admin, table: TeamTable) {
  const { data: rows } = await admin.from(table).select("profile_id");
  const ids = (rows ?? []).map((r: { profile_id: string }) => r.profile_id);
  if (ids.length === 0) return [];
  const { data: people } = await admin.from("profiles").select("id, name, email, employee_id, status").in("id", ids);
  return (people ?? []).map((p) => ({ id: p.id, name: p.name, email: p.email, employeeId: p.employee_id, active: p.status === "ACTIVE" }));
}

// The L3 or L4 approvers, in the same shape as a team.
async function levelMembers(admin: Admin, level: "L3" | "L4") {
  const { data: rows } = await admin.from("complaint_route_level_member").select("profile_id").eq("level", level).eq("is_active", true);
  const ids = (rows ?? []).map((r: { profile_id: string }) => r.profile_id);
  if (ids.length === 0) return [];
  const { data: people } = await admin.from("profiles").select("id, name, email, employee_id, status").in("id", ids);
  return (people ?? []).map((p) => ({ id: p.id, name: p.name, email: p.email, employeeId: p.employee_id, active: p.status === "ACTIVE" }));
}
