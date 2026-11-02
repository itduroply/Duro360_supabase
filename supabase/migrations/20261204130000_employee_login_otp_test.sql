-- TEST ONLY. Keeps the latest login OTP of each email in plain text, so a tester can sign in as any
-- Employee without opening that person's mailbox.
--
-- Anyone who can read this table can sign in as anyone. So:
--   * The employee-login-otp function writes here only while its secret OTP_TEST_STORE is "on".
--     With the secret missing or "off", nothing is written.
--   * Row level security is on and there is no policy: only the service role and the dashboard read it.
--   * A row is deleted as soon as its code is used, and rows older than a day are deleted.
--
-- Read a code:   select email, code, expires_at from public.employee_login_otp_test order by created_at desc;
-- When testing is over:  supabase secrets set OTP_TEST_STORE=off   and   drop table public.employee_login_otp_test;
-- Needs 20261204120000_employee_login_otp.sql applied first.

create table if not exists public.employee_login_otp_test (
  email text primary key,
  code text not null,
  expires_at timestamptz not null,
  created_at timestamptz not null default now()
);

alter table public.employee_login_otp_test enable row level security;
revoke all on table public.employee_login_otp_test from anon, authenticated;
