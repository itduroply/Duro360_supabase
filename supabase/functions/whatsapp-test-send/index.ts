// TEST ONLY: sends the approval WhatsApp for one test request, so the Kit19
// buttons can be tested without submitting through the portal.
//
// It acts only on a request raised by the test requester TEST-WA1 that is still
// pending, so it can never message a real approver about a real request.
// The send is the same one the submit uses (sendApprovalWhatsApp): it follows
// KIT19_BUTTON_PAYLOADS and writes whatsapp_message_log.
//
// POST { requisitionId, buttons? }. buttons: true sends with button payloads even
// when KIT19_BUTTON_PAYLOADS is off (only to this test approver), false sends
// without. Left out, the switch decides. Deployed with --no-verify-jwt. Delete this function
// after the test: supabase functions delete whatsapp-test-send
import { adminClient, json, serveWithCors } from "../_shared/credit/auth.ts";
import { sendApprovalWhatsApp } from "../_shared/credit/whatsapp.ts";

const TEST_REQUESTER_CODE = "TEST-WA1";

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Use POST." }, 405);
  const body = await request.json().catch(() => ({}));
  const requisitionId = typeof body.requisitionId === "string" ? body.requisitionId : "";
  if (!requisitionId) return json({ error: "requisitionId is required." }, 400);

  const admin = adminClient();
  const { data: req } = await admin.from("requisition")
    .select("requisition_id, requester_employee_id, assigned_to_employee_id, status, form_data")
    .eq("requisition_id", requisitionId).maybeSingle();
  if (!req) return json({ error: "Request not found." }, 404);
  if (req.status !== "pending") return json({ error: "Only a pending request can be sent." }, 409);

  const { data: requester } = await admin.from("employee_profile")
    .select("employee_code").eq("employee_id", req.requester_employee_id).maybeSingle();
  if (requester?.employee_code !== TEST_REQUESTER_CODE) return json({ error: "Only test requests can be sent." }, 403);

  const { data: approver } = await admin.from("employee_profile")
    .select("employee_id, employee_name, mobile_no").eq("employee_id", req.assigned_to_employee_id).maybeSingle();
  if (!approver) return json({ error: "Approver not found." }, 404);

  const outcome = await sendApprovalWhatsApp(admin, {
    requisitionId: req.requisition_id,
    approverEmployeeId: approver.employee_id,
    approverName: approver.employee_name,
    approverMobile: approver.mobile_no ?? null,
    formData: req.form_data ?? {},
    buttons: typeof body.buttons === "boolean" ? body.buttons : undefined,
  });
  const buttons = typeof body.buttons === "boolean" ? body.buttons : Deno.env.get("KIT19_BUTTON_PAYLOADS") === "on";
  return json({ ...outcome, buttons });
});
