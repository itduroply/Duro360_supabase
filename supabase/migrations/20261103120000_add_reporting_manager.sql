-- Reporting manager of an Employee, as written in the uploaded HR sheet
-- (a name, or a name with the code). Plain text: it is shown, not joined.
alter table public.profiles
  add column if not exists reporting_manager text;
