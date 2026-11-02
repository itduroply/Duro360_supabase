-- Complaint routing: level 1 is always the filer's own (direct) reporting manager,
-- whatever branch that manager is tied to. The branch check only applies to the
-- managers above level 1 (the amount-wise levels).
--
-- The branch used above level 1 is the FILER's own branch (their profile), never the
-- invoice's selling branch. A filer with no branch on record is not filtered at all.
--
-- Before: a direct manager from another branch was skipped, so a complaint filed
-- by D10588 (manager D10518, NCR) on an HP-TRICITY invoice went to D10492 as level 1.

create or replace function public.complaint_manager_at(p_filer uuid, p_wanted integer, p_branch text default null)
returns table (approver_id uuid, approver_name text, manager_level integer)
language plpgsql
stable
security definer
set search_path = public
as $$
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
$$;
revoke all on function public.complaint_manager_at(uuid, integer, text) from public, anon, authenticated;
