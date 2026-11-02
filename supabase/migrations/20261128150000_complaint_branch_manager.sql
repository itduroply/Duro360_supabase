
create or replace function public.complaint_manager_in_branch(p_profile uuid, p_branch text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select p_branch is null or btrim(p_branch) = ''
      -- no branch on record anywhere: not tied to a branch
      or (
        not exists (select 1 from public.profiles p where p.id = p_profile and p.selling_branch_id is not null)
        and not exists (select 1 from public.complaint_branch_access a where a.profile_id = p_profile)
      )
      or exists (
        select 1 from public.profiles p
        join public.selling_branches sb on sb.id = p.selling_branch_id
        where p.id = p_profile and upper(btrim(sb.name)) = upper(btrim(p_branch))
      )
      or exists (
        select 1 from public.complaint_branch_access a
        join public.selling_branches sb on sb.id = a.selling_branch_id
        where a.profile_id = p_profile and upper(btrim(sb.name)) = upper(btrim(p_branch))
      )
$$;
revoke all on function public.complaint_manager_in_branch(uuid, text) from public, anon, authenticated;

-- ── Routing: the manager at one level of the filer's line, in the branch ──
drop function if exists public.complaint_manager_at(uuid, integer);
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
begin
  select upper(trim(employee_id)) into current_code from public.profiles where id = p_filer;
  if current_code is null or current_code = '' then return; end if;

  while step < p_wanted loop
    select upper(trim(p.reporting_manager)) into next_code
    from public.profiles p
    where upper(trim(p.employee_id)) = current_code
    order by (p.status = 'ACTIVE') desc
    limit 1;
    exit when next_code is null or next_code = '' or next_code = any (seen) or next_code = current_code;
    seen := seen || next_code;

    select p.id, p.name, public.complaint_manager_in_branch(p.id, p_branch) as in_branch into person
    from public.profiles p
    where upper(trim(p.employee_id)) = next_code and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
    order by p.created_at
    limit 1;

    -- A manager from another branch is passed over and is not a level.
    if found and not person.in_branch then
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

-- ── Route preview, with the branch ────────────────────────────────────
create or replace function public.complaint_route_preview(p_complaint uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  branch text;
  m_id uuid;
  m_name text;
  m_level integer;
  l_id uuid;
  l_name text;
  l_level integer;
  wanted integer;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found or not public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status) then
    return null;
  end if;
  branch := coalesce(c.selling_branch, c.branch_name);

  select a.approver_id, a.approver_name, a.manager_level into m_id, m_name, m_level
  from public.complaint_manager_at(c.filed_by, 1, branch) a;

  select b.manager_level into wanted
  from public.complaint_approval_band b
  where b.is_active and c.amount >= b.min_amount and (b.max_amount is null or c.amount <= b.max_amount)
  order by b.min_amount desc, b.manager_level desc
  limit 1;

  if wanted is not null then
    select a.approver_id, a.approver_name, a.manager_level into l_id, l_name, l_level
    from public.complaint_manager_at(c.filed_by, wanted, branch) a;
  end if;

  return jsonb_build_object(
    'manager', case when m_id is null then null else jsonb_build_object('name', m_name, 'level', m_level) end,
    'level', case
      when l_id is null or l_id is not distinct from m_id or l_level <= coalesce(m_level, 0) then null
      else jsonb_build_object('name', l_name, 'level', l_level)
    end
  );
end;
$$;
revoke all on function public.complaint_route_preview(uuid) from public;
grant execute on function public.complaint_route_preview(uuid) to authenticated;

-- ── Decisions: the same function, now passing the complaint's branch ──
drop function if exists public.complaint_decide(uuid, uuid, text, text, integer);
-- An earlier run of this file made the same function with p_compensation.
drop function if exists public.complaint_decide(uuid, uuid, text, text, integer, numeric, text, text);
create or replace function public.complaint_decide(
  p_actor uuid,
  p_complaint uuid,
  p_decision text,
  p_reason text,
  p_version integer default null,
  p_amount numeric default null,
  p_cn_path text default null,
  p_cn_number text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  actor public.profiles%rowtype;
  stage text;
  reason text := nullif(trim(coalesce(p_reason, '')), '');
  -- The complaint value after this decision: the approver's change, or the stored amount.
  val numeric;
  editor_changes jsonb;
  wanted integer;
  r_id uuid;
  r_name text;
  r_level integer;
  v_cn_number text := nullif(trim(coalesce(p_cn_number, '')), '');
  factory_above numeric := public.complaint_factory_threshold();
  next_status text;
  n_approver_id uuid := null;
  n_approver_name text := null;
  n_level integer;
  n_requested integer;
begin
  if p_decision not in ('APPROVED', 'REJECTED') then
    raise exception 'Invalid decision.';
  end if;
  if p_decision = 'REJECTED' and reason is null then
    raise exception 'A reason is needed to reject a complaint.';
  end if;

  select * into actor from public.profiles where id = p_actor and status = 'ACTIVE';
  if not found then
    raise exception 'Your profile is not active.';
  end if;

  select * into c from public.complaints where id = p_complaint for update;
  if not found then
    raise exception 'Complaint not found.';
  end if;

  if p_version is not null and p_version <> c.version then
    raise exception 'This complaint was edited after you opened it. Close it and open it again to see the latest details.';
  end if;

  if c.status = 'PENDING_COORDINATOR' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_coordinator_member m where m.profile_id = p_actor) then
      raise exception 'Only the Complaint Coordinator can act on this complaint.';
    end if;
    stage := 'COORDINATOR';
  elsif c.status = 'PENDING_MANAGER' then
    if c.current_approver_id is distinct from p_actor and actor.role <> 'SUPERADMIN' then
      raise exception 'This complaint is not waiting on you.';
    end if;
    stage := 'MANAGER';
  elsif c.status = 'PENDING_LEVEL' then
    if c.current_approver_id is distinct from p_actor and actor.role <> 'SUPERADMIN' then
      raise exception 'This complaint is not waiting on you.';
    end if;
    stage := 'LEVEL';
  elsif c.status = 'PENDING_FACTORY' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_factory_member m where m.profile_id = p_actor) then
      raise exception 'Only the factory team can act on this complaint.';
    end if;
    stage := 'FACTORY';
  elsif c.status = 'PENDING_ACCOUNTS' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_accounts_member m where m.profile_id = p_actor) then
      raise exception 'Only the accounts team can act on this complaint.';
    end if;
    stage := 'ACCOUNTS';
  else
    raise exception 'This complaint is not waiting for approval.';
  end if;

  -- The complaint value: whoever approves may change it.
  val := c.amount;
  if p_decision = 'APPROVED' and p_amount is not null then
    val := round(p_amount, 2);
    if val <= 0 then
      raise exception 'Enter the complaint value.';
    end if;
  end if;

  -- What this stage must supply before it can approve.
  if p_decision = 'APPROVED' then
    if stage = 'MANAGER' then
      select b.manager_level into wanted
      from public.complaint_approval_band b
      where b.is_active and val >= b.min_amount and (b.max_amount is null or val <= b.max_amount)
      order by b.min_amount desc, b.manager_level desc
      limit 1;
      if wanted is null then
        raise exception 'No approval band covers this complaint value. Ask a Super Admin to set the bands.';
      end if;
    elsif stage = 'ACCOUNTS' then
      if p_cn_path is null or p_cn_path = ''
         or left(p_cn_path, length(c.id::text) + 4) <> c.id::text || '/cn-'
         or not exists (select 1 from storage.objects where bucket_id = 'complaint-docs' and name = p_cn_path) then
        raise exception 'Attach the CN copy to approve and close this complaint.';
      end if;
    end if;
  end if;

  insert into public.complaint_approval (complaint_id, stage, manager_level, approver_id, approver_name, decision, reason)
  values (c.id, stage, case when stage in ('MANAGER', 'LEVEL') then c.manager_level end, p_actor, actor.name, p_decision, reason);

  -- A changed value is saved and logged like any other edit.
  if val is distinct from c.amount then
    update public.complaints
      set amount = val, version = version + 1, edited_at = now(), edited_by_name = actor.name
      where id = c.id;
    editor_changes := jsonb_build_object('amount', jsonb_build_object('from', c.amount, 'to', val));
    insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
    values (c.id, 'COMPLAINT', p_actor, actor.name, c.version + 1, editor_changes);
  end if;

  if p_decision = 'REJECTED' then
    next_status := 'REJECTED';
    update public.complaints
      set status = next_status, rejection_reason = reason, current_approver_id = null, current_approver_name = null
      where id = c.id;

  elsif stage = 'ACCOUNTS' then
    next_status := 'CLOSED';
    update public.complaints
      set status = next_status, approved_at = now(), closed_at = now(),
          cn_path = p_cn_path, cn_number = v_cn_number,
          current_approver_id = null, current_approver_name = null
      where id = c.id;

  else
    n_level := c.manager_level;
    n_requested := c.requested_level;

    if stage = 'COORDINATOR' then
      -- Level 1: the filer's own reporting manager. With none, a Super Admin acts.
      select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
      from public.complaint_manager_at(c.filed_by, 1, coalesce(c.selling_branch, c.branch_name)) m;
      next_status := 'PENDING_MANAGER';
      n_approver_id := r_id;
      n_approver_name := coalesce(r_name, 'Super Admin (no reporting manager found)');
      n_level := r_level;
      n_requested := null;

    elsif stage = 'MANAGER' then
      -- The level approver for this complaint value. Skipped when the line
      -- has no one above the manager who just decided.
      select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
      from public.complaint_manager_at(c.filed_by, wanted, coalesce(c.selling_branch, c.branch_name)) m;
      n_requested := wanted;
      if r_id is not null and r_id <> p_actor and r_level > coalesce(c.manager_level, 0) then
        next_status := 'PENDING_LEVEL';
        n_approver_id := r_id;
        n_approver_name := r_name;
        n_level := r_level;
      elsif val > factory_above then
        next_status := 'PENDING_FACTORY';
        n_approver_name := 'Factory team';
      else
        next_status := 'PENDING_ACCOUNTS';
        n_approver_name := 'Accounts team';
      end if;

    elsif stage = 'LEVEL' then
      if val > factory_above then
        next_status := 'PENDING_FACTORY';
        n_approver_name := 'Factory team';
      else
        next_status := 'PENDING_ACCOUNTS';
        n_approver_name := 'Accounts team';
      end if;

    else
      -- FACTORY
      next_status := 'PENDING_ACCOUNTS';
      n_approver_name := 'Accounts team';
    end if;

    update public.complaints
      set status = next_status,
          current_approver_id = n_approver_id,
          current_approver_name = n_approver_name,
          manager_level = n_level,
          requested_level = n_requested
      where id = c.id;
  end if;

  return jsonb_build_object(
    'complaintId', c.id,
    'complaintNo', c.complaint_no,
    'stage', stage,
    'decision', p_decision,
    'status', next_status,
    'reason', reason,
    'filedBy', c.filed_by,
    'actorName', actor.name
  );
end;
$$;
revoke all on function public.complaint_decide(uuid, uuid, text, text, integer, numeric, text, text) from public, anon, authenticated;
