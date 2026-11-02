-- Employee login with email + OTP.
--
-- An Employee's Supabase login is an internal address (e1024@employees.duroply.local), so the
-- built-in email OTP cannot reach them. The employee-login-otp Edge Function sends a 6-digit code to
-- the work email on the profile and keeps only a hash of it here. Nobody reads or writes this table
-- except that function (service role): row level security is on and there is no policy.
--
--   code_hash   sha256 of the code, the email and a server secret. The code itself is never stored.
--   attempts    wrong guesses so far. The code is dead after 5.
--   used        set when the code works, or when a newer code replaces it.

create table if not exists public.employee_login_otp (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  code_hash text not null,
  attempts integer not null default 0,
  used boolean not null default false,
  expires_at timestamptz not null,
  created_at timestamptz not null default now()
);

create index if not exists employee_login_otp_email_idx on public.employee_login_otp (lower(email), created_at desc);

alter table public.employee_login_otp enable row level security;
revoke all on table public.employee_login_otp from anon, authenticated;
