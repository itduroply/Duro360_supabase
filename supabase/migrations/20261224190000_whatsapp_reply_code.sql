-- Dealer Unlocking: WhatsApp Approve / Reject buttons.
--
-- Each approval message now carries a short random code in its button
-- payloads ("approve:<code>", "reject:<code>"). When the approver taps a
-- button, Kit19 sends the payload to the whatsapp-webhook function, which
-- finds the message here by its code. The signed approval token is too long
-- for a button payload, so the webhook makes the token itself from this row.
--
-- reply_code  the random code sent in the buttons (16 letters and digits)
-- replied_at  when an Approve tap was acted on; a code is used only once
-- reply_action what the webhook did with the tap, for example "approve"

alter table public.whatsapp_message_log
  add column if not exists reply_code text,
  add column if not exists replied_at timestamptz,
  add column if not exists reply_action text;

create unique index if not exists whatsapp_message_log_reply_code_idx
  on public.whatsapp_message_log (reply_code)
  where reply_code is not null;
