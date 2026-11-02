-- Dealer Unlocking: WhatsApp is a third channel beside the dashboard and email.
--
-- Every WhatsApp send (or skipped send) writes one row here, so the team can
-- see who was messaged, what was sent, and why a message did not go. The Kit19
-- key and username are not stored here. They are Supabase function secrets.
--
-- Only edge functions (service role) write or read this table. No policy is
-- given to signed-in users, so the browser cannot see it.

create table if not exists public.whatsapp_message_log (
  whatsapp_message_log_id bigint generated always as identity primary key,
  requisition_id uuid references public.requisition (requisition_id) on delete set null,
  approver_employee_id bigint references public.employee_profile (employee_id) on delete set null,
  template_name text not null,
  to_number text,
  -- sent: Kit19 accepted the request. failed: Kit19 or the network refused it.
  -- skipped: nothing was sent (no mobile number, or WhatsApp is not set up).
  status text not null check (status in ('sent', 'failed', 'skipped')),
  error text,
  params jsonb,
  provider_response jsonb,
  created_at timestamptz not null default now()
);

create index if not exists whatsapp_message_log_requisition_idx
  on public.whatsapp_message_log (requisition_id, created_at desc);

alter table public.whatsapp_message_log enable row level security;
revoke all on public.whatsapp_message_log from anon, authenticated;
