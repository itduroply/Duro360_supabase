-- Employee details from the HR database, so nobody has to download an Excel
-- sheet and upload it here.
--
-- Source: the Supabase project "it.duroply@gmail.com's Project" (ref
-- yuqeafhejdawshsmrebn), public.users plus its lookup tables (regions,
-- branches, sub_branches, departments, sub_departments, grades, designations).
-- The portal reads a copy (public.hr_users), never the source directly, and
-- only sends GET: this file never writes to the source project.
--
-- What the sync does, for every user in the source:
--   1. Keeps the full record in public.hr_users (including date of birth),
--      readable by the Super Admin only.
--   2. For a person who already has a portal login (matched on employee_id),
--      updates name, mobile number, reporting manager (only if it is an
--      employee code) and the HR details below on public.profiles.
-- It does NOT create logins, and it does NOT change status, email, role,
-- permissions or selling_branch_id. The HR branch is a different list from the
-- portal's selling branches (for example HR "DELHI BRANCH OFFICE" is NCR here),
-- so it is kept apart in hr_branch.
--
-- Before the first sync, store the source project's URL and service role key in
-- Vault (Dashboard -> Project Settings -> Vault, or SQL), using the key of the
-- it.duroply project (Settings -> API):
--   select vault.create_secret('https://yuqeafhejdawshsmrebn.supabase.co', 'hr_users_url');
--   select vault.create_secret('<service role key>', 'hr_users_service_key');
-- Then run once by hand and read the result:
--   select public.sync_hr_users();
--   select * from public.sync_log where job = 'hr_users' order by id desc limit 5;

create extension if not exists http with schema extensions;
create extension if not exists pg_cron;

-- ── HR details on the profile ─────────────────────────────────────────
alter table public.profiles
  add column if not exists department text,
  add column if not exists sub_department text,
  add column if not exists designation text,
  add column if not exists grade text,
  add column if not exists region text,
  add column if not exists hr_branch text,
  add column if not exists hr_sub_branch text,
  add column if not exists date_of_joining date,
  add column if not exists leaving_date date,
  add column if not exists hr_status text,
  add column if not exists hr_synced_at timestamptz;

-- ── The full copy ─────────────────────────────────────────────────────
create table if not exists public.hr_users (
  src_id uuid primary key,
  employee_id text not null,
  full_name text,
  email text,
  phone text,
  role text,
  status text,
  region text,
  branch text,
  sub_branch text,
  department text,
  sub_department text,
  grade text,
  designation text,
  date_of_birth date,
  date_of_joining date,
  leaving_date date,
  reporting_manager text,
  src_created_at timestamptz,
  src_updated_at timestamptz,
  synced_at timestamptz not null default now()
);
create index if not exists hr_users_employee_idx on public.hr_users (upper(btrim(employee_id)));

alter table public.hr_users enable row level security;
drop policy if exists "hr_users_select_superadmin" on public.hr_users;
create policy "hr_users_select_superadmin"
  on public.hr_users for select
  to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE'));
grant select on public.hr_users to authenticated;

-- ── One GET to the source ─────────────────────────────────────────────
create or replace function public.hr_users_get(p_path text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  base_url text;
  api_key text;
  resp extensions.http_response;
begin
  select decrypted_secret into base_url from vault.decrypted_secrets where name = 'hr_users_url';
  select decrypted_secret into api_key from vault.decrypted_secrets where name = 'hr_users_service_key';
  if base_url is null or api_key is null then
    raise exception 'Vault secrets hr_users_url / hr_users_service_key are not set';
  end if;

  perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');
  -- GET only: this must never write to the source project.
  select * into resp from http((
    'GET',
    base_url || '/rest/v1/' || p_path,
    array[http_header('apikey', api_key), http_header('Authorization', 'Bearer ' || api_key)],
    null,
    null
  )::http_request);

  if resp.status <> 200 then
    raise exception 'HR database HTTP %: %', resp.status, left(resp.content, 500);
  end if;
  return resp.content::jsonb;
end;
$$;
revoke all on function public.hr_users_get(text) from public, anon, authenticated;

-- ── The sync ──────────────────────────────────────────────────────────
-- Reads every user (and the lookup names), replaces the copy, then updates the
-- profiles that match on employee_id. Returns what happened; a failed run is
-- written to sync_log and leaves the data as it was.
create or replace function public.sync_hr_users()
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  page_size constant integer := 1000;
  log_id bigint;
  regions jsonb;
  branches jsonb;
  sub_branches jsonb;
  departments jsonb;
  sub_departments jsonb;
  grades jsonb;
  designations jsonb;
  batch jsonb;
  n integer;
  offs integer := 0;
  total integer := 0;
  seen uuid[] := '{}';
  profiles_updated integer := 0;
  missing integer := 0;
begin
  -- pg_cron can start a run while a person clicked the button.
  if not pg_try_advisory_xact_lock(hashtext('public.sync_hr_users')) then
    return jsonb_build_object('ok', false, 'error', 'A sync is already running.');
  end if;

  insert into sync_log (job) values ('hr_users') returning id into log_id;

  begin
    regions := public.hr_users_get('regions?select=id,region_name&limit=1000');
    branches := public.hr_users_get('branches?select=id,branch_name&limit=1000');
    sub_branches := public.hr_users_get('sub_branches?select=id,sub_branch_name&limit=1000');
    departments := public.hr_users_get('departments?select=id,department_name&limit=1000');
    sub_departments := public.hr_users_get('sub_departments?select=id,sub_department_name&limit=1000');
    grades := public.hr_users_get('grades?select=id,grade_name&limit=1000');
    designations := public.hr_users_get('designations?select=id,designation_name&limit=1000');

    loop
      batch := public.hr_users_get('users?select=*&order=id&limit=' || page_size || '&offset=' || offs);
      n := jsonb_array_length(batch);
      exit when n = 0;

      insert into hr_users as h (
        src_id, employee_id, full_name, email, phone, role, status, region, branch, sub_branch,
        department, sub_department, grade, designation, date_of_birth, date_of_joining, leaving_date,
        reporting_manager, src_created_at, src_updated_at, synced_at
      )
      select
        u.id, btrim(u.employee_id), nullif(btrim(u.full_name), ''), nullif(btrim(u.email), ''), nullif(btrim(u.phone), ''),
        u.role, u.status, rg.region_name, br.branch_name, sb.sub_branch_name,
        dp.department_name, sd.sub_department_name, gr.grade_name, ds.designation_name,
        u.date_of_birth, u.date_of_joining, u.leaving_date,
        nullif(btrim(u.reporting_manager), ''), u.created_at, u.updated_at, now()
      from jsonb_to_recordset(batch) as u (
        id uuid, full_name text, email text, phone text, role text, status text, employee_id text,
        region_id bigint, branch_id bigint, sub_branch_id bigint, department_id bigint, sub_department_id bigint,
        grade_id bigint, designation_id bigint, date_of_birth date, date_of_joining date, leaving_date date,
        reporting_manager text, created_at timestamptz, updated_at timestamptz
      )
      left join jsonb_to_recordset(regions) as rg (id bigint, region_name text) on rg.id = u.region_id
      left join jsonb_to_recordset(branches) as br (id bigint, branch_name text) on br.id = u.branch_id
      left join jsonb_to_recordset(sub_branches) as sb (id bigint, sub_branch_name text) on sb.id = u.sub_branch_id
      left join jsonb_to_recordset(departments) as dp (id bigint, department_name text) on dp.id = u.department_id
      left join jsonb_to_recordset(sub_departments) as sd (id bigint, sub_department_name text) on sd.id = u.sub_department_id
      left join jsonb_to_recordset(grades) as gr (id bigint, grade_name text) on gr.id = u.grade_id
      left join jsonb_to_recordset(designations) as ds (id bigint, designation_name text) on ds.id = u.designation_id
      where nullif(btrim(u.employee_id), '') is not null
      on conflict (src_id) do update set
        employee_id = excluded.employee_id,
        full_name = excluded.full_name,
        email = excluded.email,
        phone = excluded.phone,
        role = excluded.role,
        status = excluded.status,
        region = excluded.region,
        branch = excluded.branch,
        sub_branch = excluded.sub_branch,
        department = excluded.department,
        sub_department = excluded.sub_department,
        grade = excluded.grade,
        designation = excluded.designation,
        date_of_birth = excluded.date_of_birth,
        date_of_joining = excluded.date_of_joining,
        leaving_date = excluded.leaving_date,
        reporting_manager = excluded.reporting_manager,
        src_created_at = excluded.src_created_at,
        src_updated_at = excluded.src_updated_at,
        synced_at = now();

      seen := seen || coalesce((select array_agg(x.id) from jsonb_to_recordset(batch) as x (id uuid)), '{}');
      total := total + n;
      offs := offs + n;
      exit when n < page_size;
    end loop;

    -- A person removed from the source leaves the copy too. An empty answer never wipes the copy.
    if total > 0 then
      delete from hr_users where src_id <> all (seen);
    end if;

    -- The profiles. Only a real change is written, so the count is true.
    update profiles p
    set name = coalesce(nullif(btrim(h.full_name), ''), p.name),
        mobile_number = coalesce(h.phone, p.mobile_number),
        -- Routing walks the reporting line by employee code, so a name is not copied.
        reporting_manager = case when h.reporting_manager ~ '^[A-Za-z]{0,3}[0-9]+$' then h.reporting_manager else p.reporting_manager end,
        department = h.department,
        sub_department = h.sub_department,
        designation = h.designation,
        grade = h.grade,
        region = h.region,
        hr_branch = h.branch,
        hr_sub_branch = h.sub_branch,
        date_of_joining = h.date_of_joining,
        leaving_date = h.leaving_date,
        hr_status = upper(h.status),
        hr_synced_at = now()
    from hr_users h
    where p.employee_id is not null
      and upper(btrim(p.employee_id)) = upper(btrim(h.employee_id))
      and (p.name, p.mobile_number, p.reporting_manager, p.department, p.sub_department, p.designation, p.grade,
           p.region, p.hr_branch, p.hr_sub_branch, p.date_of_joining, p.leaving_date, p.hr_status)
        is distinct from
          (coalesce(nullif(btrim(h.full_name), ''), p.name),
           coalesce(h.phone, p.mobile_number),
           case when h.reporting_manager ~ '^[A-Za-z]{0,3}[0-9]+$' then h.reporting_manager else p.reporting_manager end,
           h.department, h.sub_department, h.designation, h.grade, h.region, h.branch, h.sub_branch,
           h.date_of_joining, h.leaving_date, upper(h.status));
    get diagnostics profiles_updated = row_count;

    select count(*) into missing
    from hr_users h
    where not exists (select 1 from profiles p where p.employee_id is not null and upper(btrim(p.employee_id)) = upper(btrim(h.employee_id)));

    update sync_log set status = 'OK', finished_at = now(), rows_received = total where id = log_id;
    return jsonb_build_object('ok', true, 'received', total, 'profilesUpdated', profiles_updated, 'withoutLogin', missing);
  exception when others then
    -- The writes above roll back; the log row (inserted before this block) stays.
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return jsonb_build_object('ok', false, 'error', sqlerrm);
  end;
end;
$$;
revoke all on function public.sync_hr_users() from public, anon, authenticated;

-- ── For the Super Admin on the Users page ─────────────────────────────
create or replace function public.sync_hr_users_now()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE') then
    raise exception 'Only a Super Admin can sync from the HR database.';
  end if;
  return public.sync_hr_users();
end;
$$;
revoke all on function public.sync_hr_users_now() from public, anon;
grant execute on function public.sync_hr_users_now() to authenticated;

-- The last run, and the people in the HR database who have no portal login yet.
create or replace function public.hr_users_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  last_run record;
begin
  if not exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE') then
    raise exception 'Only a Super Admin can read the HR sync status.';
  end if;
  select started_at, finished_at, status, rows_received, error into last_run
  from public.sync_log where job = 'hr_users' order by id desc limit 1;

  return jsonb_build_object(
    'lastRun', case when last_run.started_at is null then null else jsonb_build_object(
      'startedAt', last_run.started_at, 'finishedAt', last_run.finished_at,
      'status', last_run.status, 'rows', last_run.rows_received, 'error', last_run.error) end,
    'inCopy', (select count(*) from public.hr_users),
    'withoutLogin', coalesce((
      select jsonb_agg(jsonb_build_object('employeeId', h.employee_id, 'name', h.full_name, 'department', h.department,
                                          'designation', h.designation, 'status', h.status) order by h.employee_id)
      from public.hr_users h
      where not exists (select 1 from public.profiles p where p.employee_id is not null and upper(btrim(p.employee_id)) = upper(btrim(h.employee_id)))
    ), '[]'::jsonb)
  );
end;
$$;
revoke all on function public.hr_users_status() from public, anon;
grant execute on function public.hr_users_status() to authenticated;

-- Every night at 02:00 India time. Until the Vault secrets are set, the run is
-- written to sync_log as FAILED and nothing else happens.
select cron.schedule('sync-hr-users', '30 20 * * *', $$select public.sync_hr_users()$$);
