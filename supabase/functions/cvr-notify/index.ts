// Customer Requisition mails.
//
// The database decides who gets each mail (cvr_save / cvr_decide queue it in cvr_mail_outbox
// and return its id). The browser passes that id here; this function sends the mail once and
// marks it sent. A caller can only send a mail they queued themselves.
import { adminClient, authenticatedUser, json, sendMailBestEffort, serveWithCors } from "../_shared/credit/auth.ts";

function escapeHtml(value: string) {
  return value.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
}

serveWithCors(async (request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const user = await authenticatedUser(request);
  if (!user) return json({ error: "Not signed in" }, 401);

  const { mailId } = await request.json().catch(() => ({}));
  if (typeof mailId !== "string" || !mailId) return json({ error: "mailId is required" }, 400);

  const admin = adminClient();
  const { data: mail, error } = await admin
    .from("cvr_mail_outbox")
    .select("id, to_emails, subject, body, created_by, sent_at")
    .eq("id", mailId)
    .maybeSingle();
  if (error) return json({ error: error.message }, 500);
  if (!mail || mail.created_by !== user.id) return json({ error: "Mail not found" }, 404);
  if (mail.sent_at) return json({ notified: true, already: true });

  // Claim it first, so a double click cannot send it twice.
  const { data: claimed } = await admin
    .from("cvr_mail_outbox")
    .update({ sent_at: new Date().toISOString() })
    .eq("id", mailId)
    .is("sent_at", null)
    .select("id");
  if (!claimed?.length) return json({ notified: true, already: true });

  const to = (mail.to_emails as string[]).join(", ");
  const html = `<div style="font-family:Arial,sans-serif;font-size:14px;white-space:pre-wrap">${escapeHtml(mail.body)}</div>`;
  const outcome = await sendMailBestEffort(to, mail.subject, mail.body, html, "cvr-notify");
  if (!outcome.notified && !outcome.pending) {
    await admin.from("cvr_mail_outbox").update({ sent_at: null, error: outcome.error ?? "Send failed" }).eq("id", mailId);
  }
  return json(outcome);
});
