-- Dealer Unlocking: keeps every call Kit19 makes to the WhatsApp webhook.
--
-- Step one of WhatsApp approve and reject: the raw body is saved as it
-- arrives, so the real format of a button reply can be read here before any
-- parsing code is written. Only edge functions (service role) use this table.

create table if not exists public.whatsapp_incoming_log (
  whatsapp_incoming_log_id bigint generated always as identity primary key,
  method text,
  query text,
  headers jsonb,
  body text,
  -- What the function did with the call, for example "approve HTTP 200: ...".
  result text,
  created_at timestamptz not null default now()
);

alter table public.whatsapp_incoming_log enable row level security;
revoke all on public.whatsapp_incoming_log from anon, authenticated;
