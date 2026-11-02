-- HR status now decides who can log in.
--
-- Before: sync_hr_users copied the HR status into profiles.hr_status only, and
-- left profiles.status alone. So people marked inactive in the HR database
-- (268 on 11 Dec 2026) kept an ACTIVE portal login.
--
-- Now, for every login matched on employee_id (Super Admin excluded):
--   * HR status inactive  -> profiles.status = 'INACTIVE', and the open
--     sessions of the people switched off in this run are ended.
--   * HR status active, and the last sync saw them inactive -> 'ACTIVE' again.
--   * HR status active, login switched off by hand -> stays INACTIVE.
-- The login page already refuses any profile whose status is not ACTIVE.
--
-- Run this file, then run the sync once:
--   select public.sync_hr_users();

CREATE OR REPLACE FUNCTION public.sync_hr_users()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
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
  newly_off uuid[] := '{}';
  turned_off integer := 0;
  turned_on integer := 0;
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

    -- Logins that go INACTIVE in this run. Their open sessions end below.
    select coalesce(array_agg(p.id), '{}') into newly_off
    from profiles p
    join hr_users h on upper(btrim(p.employee_id)) = upper(btrim(h.employee_id))
    where p.employee_id is not null
      and p.role <> 'SUPERADMIN'
      and p.status = 'ACTIVE'
      and upper(btrim(h.status)) = 'INACTIVE';
    turned_off := coalesce(array_length(newly_off, 1), 0);

    -- People HR made active again (the last sync saw them INACTIVE).
    select count(*) into turned_on
    from profiles p
    join hr_users h on upper(btrim(p.employee_id)) = upper(btrim(h.employee_id))
    where p.employee_id is not null
      and p.role <> 'SUPERADMIN'
      and p.status = 'INACTIVE'
      and p.hr_status = 'INACTIVE'
      and upper(btrim(h.status)) = 'ACTIVE';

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
        status = case
          -- The Super Admin is never switched off by HR data.
          when p.role = 'SUPERADMIN' then p.status
          -- Inactive in HR: no login.
          when upper(btrim(h.status)) = 'INACTIVE' then 'INACTIVE'
          -- Active again in HR, after the sync had switched it off: login again.
          -- A login a Super Admin switched off by hand (HR still active) stays off.
          when upper(btrim(h.status)) = 'ACTIVE' and p.hr_status = 'INACTIVE' then 'ACTIVE'
          else p.status
        end,
        hr_synced_at = now()
    from hr_users h
    where p.employee_id is not null
      and upper(btrim(p.employee_id)) = upper(btrim(h.employee_id))
      and (p.name, p.mobile_number, p.reporting_manager, p.department, p.sub_department, p.designation, p.grade,
           p.region, p.hr_branch, p.hr_sub_branch, p.date_of_joining, p.leaving_date, p.hr_status, p.status)
        is distinct from
          (coalesce(nullif(btrim(h.full_name), ''), p.name),
           coalesce(h.phone, p.mobile_number),
           case when h.reporting_manager ~ '^[A-Za-z]{0,3}[0-9]+$' then h.reporting_manager else p.reporting_manager end,
           h.department, h.sub_department, h.designation, h.grade, h.region, h.branch, h.sub_branch,
           h.date_of_joining, h.leaving_date, upper(h.status),
           case
             -- The Super Admin is never switched off by HR data.
             when p.role = 'SUPERADMIN' then p.status
             -- Inactive in HR: no login.
             when upper(btrim(h.status)) = 'INACTIVE' then 'INACTIVE'
             -- Active again in HR, after the sync had switched it off: login again.
             -- A login a Super Admin switched off by hand (HR still active) stays off.
             when upper(btrim(h.status)) = 'ACTIVE' and p.hr_status = 'INACTIVE' then 'ACTIVE'
             else p.status
           end);
    get diagnostics profiles_updated = row_count;

    -- Sign out the people just switched off, so an open tab stops working too.
    if turned_off > 0 then
      delete from auth.refresh_tokens where user_id = any (newly_off::text[]);
      delete from auth.sessions where user_id = any (newly_off);
    end if;

    select count(*) into missing
    from hr_users h
    where not exists (select 1 from profiles p where p.employee_id is not null and upper(btrim(p.employee_id)) = upper(btrim(h.employee_id)));

    update sync_log set status = 'OK', finished_at = now(), rows_received = total where id = log_id;
    return jsonb_build_object('ok', true, 'received', total, 'profilesUpdated', profiles_updated, 'withoutLogin', missing,
                              'deactivated', turned_off, 'reactivated', turned_on);
  exception when others then
    -- The writes above roll back; the log row (inserted before this block) stays.
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return jsonb_build_object('ok', false, 'error', sqlerrm);
  end;
end;
$function$;

revoke all on function public.sync_hr_users() from public, anon, authenticated;
