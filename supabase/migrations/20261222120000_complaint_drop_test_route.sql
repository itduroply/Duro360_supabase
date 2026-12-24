-- Remove the temporary complaint test routing (20261203160000_complaint_test_route.sql,
-- 20261203170000_complaint_test_route_fix.sql). Deploy the complaint-approvals edge function
-- without testRoute.ts BEFORE running this, or complaint mails fail until it is deployed.

begin;

-- 1. complaint_manager_at without the test-routing block. Everything else is unchanged.
create or replace function public.complaint_manager_at(p_filer uuid, p_wanted integer, p_branch text default null::text)
 returns table(approver_id uuid, approver_name text, manager_level integer)
 language plpgsql
 stable security definer
 set search_path to 'public'
as $function$
declare
  current_code text;
  next_code text;
  seen text[] := '{}';
  step integer := 0;
  found_id uuid;
  found_name text;
  found_level integer;
  person record;
  filer_branch text;
begin
  select upper(trim(p.employee_id)), sb.name into current_code, filer_branch
  from public.profiles p
  left join public.selling_branches sb on sb.id = p.selling_branch_id
  where p.id = p_filer;
  if current_code is null or current_code = '' then return; end if;

  while step < p_wanted loop
    select upper(trim(p.reporting_manager)) into next_code
    from public.profiles p
    where upper(trim(p.employee_id)) = current_code
    order by (p.status = 'ACTIVE') desc
    limit 1;
    exit when next_code is null or next_code = '' or next_code = any (seen) or next_code = current_code;
    seen := seen || next_code;

    select p.id, p.name, public.complaint_manager_in_branch(p.id, filer_branch) as in_branch into person
    from public.profiles p
    where upper(trim(p.employee_id)) = next_code and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
    order by p.created_at
    limit 1;

    -- (p_branch, the invoice's branch, is no longer used.)
    -- Level 1 (step = 0) is the direct manager and is never passed over.
    -- Above that, a manager from another branch is passed over and is not a level.
    if found and not person.in_branch and step >= 1 then
      current_code := next_code;
      continue;
    end if;

    step := step + 1;
    if found then
      found_id := person.id;
      found_name := person.name;
      found_level := step;
    end if;
    current_code := next_code;
  end loop;

  if found_id is null then return; end if;
  return query select found_id, found_name, found_level;
end;
$function$;

-- 2. The test-routing functions and table. No cascade: stop if anything else still uses them.
drop function public.complaint_test_mail_to(uuid, text, integer);
drop function public.complaint_test_route_get();
drop function public.complaint_test_route_save(jsonb);
drop function public.complaint_test_route_clear();
drop function public.complaint_test_is_superadmin();
drop table public.complaint_test_route;

commit;

-- Check: all three should return 0.
select
  (select count(*) from pg_proc where proname like 'complaint_test%')                         as test_functions_left,
  (select count(*) from information_schema.tables where table_name = 'complaint_test_route') as test_table_left,
  (select count(*) from pg_proc where proname = 'complaint_manager_at'
     and prosrc ilike '%complaint_test_route%')                                               as manager_at_still_uses_test;
