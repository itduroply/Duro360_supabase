-- Complaint routing with L2 / L3 / L4.
-- Needs 20261222130000_complaint_route_matrix.sql first (table complaint_route_level_member).
--
-- Route after the Coordinator and the reporting manager (L1):
--   band level 2 (0 to 25,000)      : L2 > Accounts
--   band level 3 (25,001 to 50,000) : L3 > Accounts
--   band level 4 (above 50,000)     : Factory > L4 > Accounts
-- The amounts come from complaint_approval_band (Approval settings screen).
--
-- L1 = the filer's reporting manager (complaint_manager_at level 1, as before).
-- L2 = L1's reporting manager. A manager with no active login is passed over and the
--      next one up is taken. No branch check.
-- L3 / L4 = the people in complaint_route_level_member (set on the Approval settings
--      screen). Any one active member of the pool can approve.
-- Skips, so nobody approves twice for the same authority:
--   L2 is an L3 or L4 person -> L1 approves as L2 too; the complaint goes to accounts.
--   L1 is an L3 or L4 person -> the L3 step is skipped.
--   L1 is an L4 person       -> the L4 step is skipped (the factory step is not).
-- While a complaint waits on a pool, current_approver_id is null, manager_level and
-- requested_level hold 3 or 4, and current_approver_name names the pool.

begin;

-- ── Helpers ─────────────────────────────────────────────────────────

-- Is this profile an active member of L3 / L4 (p_level 3 or 4)?
create or replace function public.complaint_in_level(p_profile uuid, p_level integer)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.complaint_route_level_member m
    join public.profiles p on p.id = m.profile_id
    where m.profile_id = p_profile
      and m.level = 'L' || p_level
      and m.is_active
      and p.status = 'ACTIVE'
  )
$$;

-- "L3 (Dippaman Samanta, Jayanth R)": the pool's name for current_approver_name.
create or replace function public.complaint_level_pool_name(p_level integer)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select 'L' || p_level || coalesce(' (' || string_agg(p.name, ', ' order by p.name) || ')', ' (nobody set)')
  from public.complaint_route_level_member m
  join public.profiles p on p.id = m.profile_id
  where m.level = 'L' || p_level and m.is_active and p.status = 'ACTIVE'
$$;

-- L2: L1's reporting manager. A manager with no active Admin login is passed over.
create or replace function public.complaint_level2(p_l1 uuid)
returns table (approver_id uuid, approver_name text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  current_code text;
  next_code text;
  seen text[] := '{}';
  person record;
begin
  select upper(btrim(p.employee_id)) into current_code from public.profiles p where p.id = p_l1;
  if current_code is null or current_code = '' then return; end if;
  seen := array[current_code];

  loop
    select upper(nullif(btrim(p.reporting_manager), '')) into next_code
    from public.profiles p
    where upper(btrim(p.employee_id)) = current_code
    order by (p.status = 'ACTIVE') desc
    limit 1;
    exit when next_code is null or next_code = any (seen);
    seen := seen || next_code;

    select p.id, p.name into person
    from public.profiles p
    where upper(btrim(p.employee_id)) = next_code and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
    order by p.created_at
    limit 1;
    if found then
      return query select person.id, person.name;
      return;
    end if;
    current_code := next_code;
  end loop;
end;
$$;

-- Where a complaint goes after L1 for this value.
--   band      : the band level (2, 3 or 4); null when no band covers the value.
--   factory   : the factory team acts first (band level 4).
--   level     : the level that approves next (2, 3 or 4); null = straight to accounts.
--   approver_id / approver_name : the L2 person; for L3 / L4 the id is null and the name is the pool.
--   note      : why a step is skipped.
create or replace function public.complaint_level_target(p_l1 uuid, p_amount numeric, p_actor uuid default null)
returns table (band integer, factory boolean, level integer, approver_id uuid, approver_name text, note text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  wanted integer;
  l2_id uuid;
  l2_name text;
begin
  select b.manager_level into wanted
  from public.complaint_approval_band b
  where b.is_active and p_amount >= b.min_amount and (b.max_amount is null or p_amount <= b.max_amount)
  order by b.min_amount desc, b.manager_level desc
  limit 1;

  if wanted is null then
    return query select null::integer, false, null::integer, null::uuid, null::text, 'No approval band covers this value.'::text;
    return;
  end if;

  if wanted <= 2 then
    if p_l1 is null then
      return query select wanted, false, null::integer, null::uuid, null::text, 'No reporting manager, so no L2.'::text;
      return;
    end if;
    select a.approver_id, a.approver_name into l2_id, l2_name from public.complaint_level2(p_l1) a;
    if l2_id is null or l2_id = p_l1 or l2_id is not distinct from p_actor then
      return query select wanted, false, null::integer, null::uuid, null::text, 'No L2 above the reporting manager.'::text;
    elsif public.complaint_in_level(l2_id, 3) or public.complaint_in_level(l2_id, 4) then
      return query select wanted, false, null::integer, null::uuid, null::text, 'L1 acts as L2.'::text;
    else
      return query select wanted, false, 2, l2_id, l2_name, null::text;
    end if;
    return;
  end if;

  if wanted = 3 then
    if p_l1 is not null and (public.complaint_in_level(p_l1, 3) or public.complaint_in_level(p_l1, 4)) then
      return query select wanted, false, null::integer, null::uuid, null::text, 'The reporting manager is an L3 / L4 approver.'::text;
    elsif p_actor is not null and (public.complaint_in_level(p_actor, 3) or public.complaint_in_level(p_actor, 4)) then
      return query select wanted, false, null::integer, null::uuid, null::text, 'Approved by an L3 / L4 approver.'::text;
    else
      return query select wanted, false, 3, null::uuid, public.complaint_level_pool_name(3), null::text;
    end if;
    return;
  end if;

  -- Level 4 and above: the factory first, then L4.
  if p_l1 is not null and public.complaint_in_level(p_l1, 4) then
    return query select wanted, true, null::integer, null::uuid, null::text, 'The reporting manager is an L4 approver.'::text;
  else
    return query select wanted, true, 4, null::uuid, public.complaint_level_pool_name(4), null::text;
  end if;
end;
$$;

-- Does the signed-in person belong to the pool this complaint waits on?
create or replace function public.complaint_level_mine(p_complaint uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.complaints c
    where c.id = p_complaint
      and c.status = 'PENDING_LEVEL'
      and c.current_approver_id is null
      and c.requested_level in (3, 4)
      and public.complaint_in_level(auth.uid(), c.requested_level)
  )
$$;

revoke all on function public.complaint_in_level(uuid, integer) from public, anon;
revoke all on function public.complaint_level_pool_name(integer) from public, anon;
revoke all on function public.complaint_level2(uuid) from public, anon;
revoke all on function public.complaint_level_target(uuid, numeric, uuid) from public, anon;
revoke all on function public.complaint_level_mine(uuid) from public, anon;
grant execute on function public.complaint_in_level(uuid, integer) to authenticated;
grant execute on function public.complaint_level_pool_name(integer) to authenticated;
grant execute on function public.complaint_level2(uuid) to authenticated;
grant execute on function public.complaint_level_target(uuid, numeric, uuid) to authenticated;
grant execute on function public.complaint_level_mine(uuid) to authenticated;

-- ── Who a complaint waits on ────────────────────────────────────────

create or replace function public.complaint_waits_on_me(p_status text, p_approver uuid, p_level integer)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select (p_status = 'PENDING_COORDINATOR' and public.is_complaint_coordinator())
      or (p_status in ('PENDING_MANAGER', 'PENDING_LEVEL') and p_approver = auth.uid())
      or (p_status = 'PENDING_LEVEL' and p_approver is null and p_level in (3, 4) and public.complaint_in_level(auth.uid(), p_level))
      or (p_status = 'PENDING_FACTORY' and public.is_complaint_factory_member())
      or (p_status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
      or (p_status = 'PENDING_MANAGER' and p_approver is null
          and exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE'))
$$;
revoke all on function public.complaint_waits_on_me(text, uuid, integer) from public, anon;
grant execute on function public.complaint_waits_on_me(text, uuid, integer) to authenticated;

create or replace function public.my_complaint_approvals()
returns setof public.complaints
language sql
stable
security definer
set search_path = public
as $$
  select c.* from public.complaints c
  where public.complaint_waits_on_me(c.status, c.current_approver_id, c.requested_level)
  order by c.created_at desc
$$;

create or replace function public.my_complaint_access()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'canFile', public.can_manage_complaints(),
    'isAccounts', public.is_complaint_accounts_member(),
    'isCoordinator', public.is_complaint_coordinator(),
    'isFactory', public.is_complaint_factory_member(),
    'levels', to_jsonb(array_remove(array[
                case when public.complaint_in_level(auth.uid(), 3) then 3 end,
                case when public.complaint_in_level(auth.uid(), 4) then 4 end], null)),
    'pending', (select count(*) from public.complaints c where public.complaint_waits_on_me(c.status, c.current_approver_id, c.requested_level)),
    'hasHistory', exists (select 1 from public.complaint_approval a where a.approver_id = auth.uid())
  )
$$;

-- The old two-argument check had no way to know the pool. Its only callers are replaced above.
drop function if exists public.complaint_waits_on_me(text, uuid);

create or replace function public.can_see_complaint(p_id uuid, p_filed_by uuid, p_current_approver uuid, p_status text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.can_manage_complaints()
      or p_filed_by = auth.uid()
      or p_current_approver = auth.uid()
      or (p_status in ('PENDING_COORDINATOR', 'PENDING_MANAGER', 'CLOSED') and public.is_complaint_coordinator())
      or (p_status = 'PENDING_LEVEL' and p_current_approver is null and public.complaint_level_mine(p_id))
      or (p_status = 'PENDING_FACTORY' and public.is_complaint_factory_member())
      or (p_status in ('PENDING_ACCOUNTS', 'CLOSED') and public.is_complaint_accounts_member())
      or public.complaint_acted_by_me(p_id)
$$;

-- A pool member may save a remark at the L3 / L4 step.
create or replace function public.complaint_save_remark(p_complaint uuid, p_remarks text, p_changes jsonb default '[]'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  v_text text := nullif(btrim(coalesce(p_remarks, '')), '');
  v_changes jsonb := case when jsonb_typeof(p_changes) = 'array' then p_changes else '[]'::jsonb end;
  v_stage text;
  v_name text;
  v_allowed boolean;
  r public.complaint_saved_remark%rowtype;
begin
  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;

  v_stage := case c.status
    when 'PENDING_COORDINATOR' then 'COORDINATOR'
    when 'PENDING_MANAGER' then 'MANAGER'
    when 'PENDING_LEVEL' then 'LEVEL'
    when 'PENDING_FACTORY' then 'FACTORY'
    when 'PENDING_ACCOUNTS' then 'ACCOUNTS'
    else null
  end;
  if v_stage is null then raise exception 'This complaint is not waiting for a decision.'; end if;

  v_allowed := public.vc_is_superadmin() or case v_stage
    when 'COORDINATOR' then public.is_complaint_coordinator()
    when 'MANAGER' then c.current_approver_id = auth.uid()
    when 'LEVEL' then c.current_approver_id = auth.uid()
                      or (c.current_approver_id is null and c.requested_level in (3, 4) and public.complaint_in_level(auth.uid(), c.requested_level))
    when 'FACTORY' then public.is_complaint_factory_member()
    when 'ACCOUNTS' then public.is_complaint_accounts_member()
  end;
  if not coalesce(v_allowed, false) then raise exception 'You cannot save a remark on this complaint.'; end if;

  if v_text is null then
    delete from public.complaint_saved_remark where complaint_id = p_complaint and stage = v_stage;
    return null;
  end if;
  if length(v_text) > 2000 then raise exception 'A remark can be up to 2000 characters.'; end if;
  if jsonb_array_length(v_changes) > 50 then raise exception 'Too many changes in one save.'; end if;

  select name into v_name from public.profiles where id = auth.uid();
  insert into public.complaint_saved_remark (complaint_id, stage, manager_level, remarks, changes, author_id, author_name, saved_at)
  values (p_complaint, v_stage, case when v_stage in ('MANAGER', 'LEVEL') then c.manager_level end, v_text, v_changes, auth.uid(), v_name, now())
  on conflict (complaint_id, stage) do update
    set remarks = excluded.remarks, manager_level = excluded.manager_level,
        changes = public.complaint_saved_remark.changes || excluded.changes,
        author_id = excluded.author_id, author_name = excluded.author_name, saved_at = excluded.saved_at
  returning * into r;
  return to_jsonb(r);
end;
$$;

-- ── The decision ────────────────────────────────────────────────────

create or replace function public.complaint_decide(p_actor uuid, p_complaint uuid, p_decision text, p_reason text, p_version integer default null, p_amount numeric default null, p_cn_path text default null, p_cn_number text default null, p_criteria text[] default null)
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
  r_id uuid;
  r_name text;
  r_level integer;
  l1_id uuid;
  t record;
  t_note text;
  v_cn_number text := nullif(trim(coalesce(p_cn_number, '')), '');
  next_status text;
  n_approver_id uuid := null;
  n_approver_name text := null;
  n_level integer;
  n_requested integer;
  criteria_text text;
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
    if actor.role <> 'SUPERADMIN' then
      if c.current_approver_id is not null then
        if c.current_approver_id <> p_actor then
          raise exception 'This complaint is not waiting on you.';
        end if;
      elsif not (c.requested_level in (3, 4) and public.complaint_in_level(p_actor, c.requested_level)) then
        raise exception 'Only an L% approver can act on this complaint.', coalesce(c.requested_level::text, '');
      end if;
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

  -- Level 1 (reporting manager) rejection criteria. Any ticked criterion rejects
  -- the complaint and closes it. The reason keeps the criteria with the remark.
  if p_criteria is not null and cardinality(p_criteria) > 0 then
    if stage <> 'MANAGER' then
      raise exception 'Rejection criteria apply only at the reporting manager step.';
    end if;
    if p_decision <> 'REJECTED' then
      raise exception 'A complaint that meets a rejection criterion can only be rejected.';
    end if;
    select string_agg(
             case k
               when 'ONE_SIDE_LAMINATION' then 'One-side lamination/veneer pasting'
               when 'OTHER_COMPANY_MATERIAL' then 'Use of other company material'
               when 'DEALER_GODOWN_DAMAGE' then 'Dealer godown handling damage'
               when 'MINOR_THICKNESS_VARIATION' then 'Minor thickness variation'
               when 'MINOR_PINHOLES' then 'Minor pinholes'
               when 'MINOR_CORE_GAPS' then 'Minor core gaps'
               else null
             end, '; ' order by o)
      into criteria_text
      from unnest(p_criteria) with ordinality as t(k, o);
    if criteria_text is null
       or (select count(*) from unnest(p_criteria) k
           where k not in ('ONE_SIDE_LAMINATION','OTHER_COMPANY_MATERIAL','DEALER_GODOWN_DAMAGE','MINOR_THICKNESS_VARIATION','MINOR_PINHOLES','MINOR_CORE_GAPS')) > 0 then
      raise exception 'Unknown rejection criterion.';
    end if;
    reason := 'Rejection criteria: ' || criteria_text || '. ' || coalesce(reason, '');
  end if;

  -- The complaint value: whoever approves may change it.
  val := c.amount;
  if p_decision = 'APPROVED' and p_amount is not null then
    val := round(p_amount, 2);
    if val <= 0 then
      raise exception 'Enter the complaint value.';
    end if;
  end if;

  -- Where it goes after L1, for MANAGER and FACTORY approvals.
  if p_decision = 'APPROVED' and stage in ('MANAGER', 'FACTORY') then
    select a.approver_id into l1_id from public.complaint_manager_at(c.filed_by, 1, null) a;
    select * into t from public.complaint_level_target(l1_id, val, p_actor);
    t_note := t.note;
    if t.band is null then
      raise exception 'No approval band covers this complaint value. Ask a Super Admin to set the bands.';
    end if;
    if t.level in (3, 4) and t.approver_name like '%(nobody set)' then
      raise exception 'No L% approver is set. Ask a Super Admin to add one on the Approval settings page.', t.level;
    end if;
  elsif p_decision = 'APPROVED' and stage = 'ACCOUNTS' then
    if p_cn_path is null or p_cn_path = ''
       or left(p_cn_path, length(c.id::text) + 4) <> c.id::text || '/cn-'
       or not exists (select 1 from storage.objects where bucket_id = 'complaint-docs' and name = p_cn_path) then
      raise exception 'Attach the CN copy to approve and close this complaint.';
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
      -- L1: the filer's own reporting manager. With none, a Super Admin acts.
      select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
      from public.complaint_manager_at(c.filed_by, 1, null) m;
      next_status := 'PENDING_MANAGER';
      n_approver_id := r_id;
      n_approver_name := coalesce(r_name, 'Super Admin (no reporting manager found)');
      n_level := r_level;
      n_requested := null;

    elsif stage = 'LEVEL' then
      next_status := 'PENDING_ACCOUNTS';
      n_approver_name := 'Accounts team';

    elsif stage = 'MANAGER' and t.factory then
      -- Band level 4: the factory team first. L4 comes after the factory approves.
      next_status := 'PENDING_FACTORY';
      n_approver_name := 'Factory team';
      n_requested := t.band;

    elsif t.level is not null then
      -- MANAGER (band 2 or 3) or FACTORY (band 4): the level approver.
      next_status := 'PENDING_LEVEL';
      n_approver_id := t.approver_id;
      n_approver_name := t.approver_name;
      n_level := t.level;
      n_requested := t.level;

    else
      next_status := 'PENDING_ACCOUNTS';
      n_approver_name := 'Accounts team';
      n_requested := t.band;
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
    'actorName', actor.name,
    'note', t_note
  );
end;
$$;

-- ── Route preview for the complaint screen ──────────────────────────
-- { manager: {name, level: 1} | null, level: {name, level} | null, factory: bool, note }

create or replace function public.complaint_route_preview(p_complaint uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  m_id uuid;
  m_name text;
  m_level integer;
  t record;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found or not public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status) then
    return null;
  end if;

  select a.approver_id, a.approver_name, a.manager_level into m_id, m_name, m_level
  from public.complaint_manager_at(c.filed_by, 1, null) a;

  select * into t from public.complaint_level_target(m_id, c.amount, null);

  return jsonb_build_object(
    'manager', case when m_id is null then null else jsonb_build_object('name', m_name, 'level', m_level) end,
    'level', case when t.level is null then null else jsonb_build_object('name', t.approver_name, 'level', t.level) end,
    'factory', coalesce(t.factory, false),
    'note', t.note
  );
end;
$$;

-- ── Route table: same rules as the flow ─────────────────────────────

drop view if exists public.complaint_route_matrix;
create view public.complaint_route_matrix as
with emp as (
  select distinct on (upper(btrim(p.employee_id)))
         p.id, upper(btrim(p.employee_id)) as code, p.name, p.selling_branch_id, p.status
  from public.profiles p
  where nullif(btrim(p.employee_id), '') is not null and p.role in ('ADMIN', 'SUPERADMIN')
  order by upper(btrim(p.employee_id)), (p.status = 'ACTIVE') desc, p.created_at
),
names as (
  select
    (select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name)
       from public.complaint_coordinator_member x join public.profiles p on p.id = x.profile_id) as coordinator,
    (select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name)
       from public.complaint_route_level_member x join public.profiles p on p.id = x.profile_id
       where x.level = 'L3' and x.is_active and p.status = 'ACTIVE') as l3,
    (select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name)
       from public.complaint_factory_member x join public.profiles p on p.id = x.profile_id) as factory,
    (select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name)
       from public.complaint_route_level_member x join public.profiles p on p.id = x.profile_id
       where x.level = 'L4' and x.is_active and p.status = 'ACTIVE') as l4,
    (select string_agg(p.name || ' (' || p.employee_id || ')', ', ' order by p.name)
       from public.complaint_accounts_member x join public.profiles p on p.id = x.profile_id) as accounts
),
base as (
  select e.*,
         coalesce(sb.code, hsb.code, nullif(btrim(h.branch), '')) as branch_code,
         l1.approver_id as l1_id, l1.approver_name as l1_name,
         l1p.employee_id as l1_code
  from emp e
  left join public.selling_branches sb on sb.id = e.selling_branch_id
  left join public.hr_users h on upper(btrim(h.employee_id)) = e.code
  left join public.selling_branches hsb on upper(btrim(hsb.name)) =
       case upper(btrim(h.branch))
         when 'HP- TRICITY'  then 'HP-TRICITY'
         when 'ORISSA'       then 'ODISHA'
         when 'KOLKATA(H.O)' then 'KOLKATA CORPORATE OFFICE'
         when 'WESTERN U.P'  then 'WEST U.P.'
         else upper(btrim(h.branch))
       end
  left join lateral public.complaint_manager_at(e.id, 1, null) l1 on true
  left join public.profiles l1p on l1p.id = l1.approver_id
),
withl2 as (
  select b.*,
         l2.approver_id as l2_id, l2.approver_name as l2_name, l2p.employee_id as l2_code,
         b.l1_id is not null and (public.complaint_in_level(b.l1_id, 3) or public.complaint_in_level(b.l1_id, 4)) as l1_is_l3_l4,
         b.l1_id is not null and public.complaint_in_level(b.l1_id, 4) as l1_is_l4,
         l2.approver_id is not null and (public.complaint_in_level(l2.approver_id, 3) or public.complaint_in_level(l2.approver_id, 4)) as l2_is_l3_l4
  from base b
  left join lateral public.complaint_level2(b.l1_id) l2 on b.l1_id is not null
  left join public.profiles l2p on l2p.id = l2.approver_id
)
select
  w.name as emp_name,
  w.code as emp_id,
  w.branch_code as branch_id,
  case when w.status = 'ACTIVE' then 'Active' else 'Inactive' end as status,
  n.coordinator,
  w.l1_name || ' (' || w.l1_code || ')' as l1,
  case
    when w.l1_id is null or w.l2_id is null then null
    when w.l2_is_l3_l4 then w.l1_name || ' (' || w.l1_code || ')'
    else w.l2_name || ' (' || w.l2_code || ')'
  end as l2,
  case
    when w.l1_id is null then 'No reporting manager: a Super Admin acts as L1'
    when w.l2_id is null then 'No L2 above L1'
    when w.l2_is_l3_l4 then 'L1 acts as L2'
  end as l2_note,
  n.l3,
  n.factory,
  n.l4,
  n.accounts,
  case
    when w.l1_id is null then 'Coordinator > Super Admin > Accounts'
    when w.l2_id is null then 'Coordinator > L1 > Accounts'
    when w.l2_is_l3_l4 then 'Coordinator > L1 (also L2) > Accounts'
    else 'Coordinator > L1 > L2 > Accounts'
  end as route_l2_band,
  case
    when w.l1_is_l3_l4 then 'Coordinator > L1 (is L3/L4) > Accounts'
    else 'Coordinator > ' || case when w.l1_id is null then 'Super Admin' else 'L1' end || ' > L3 > Accounts'
  end as route_l3_band,
  case
    when w.l1_is_l4 then 'Coordinator > L1 (is L4) > Factory > Accounts'
    else 'Coordinator > ' || case when w.l1_id is null then 'Super Admin' else 'L1' end || ' > Factory > L4 > Accounts'
  end as route_l4_band
from withl2 w
cross join names n;

revoke all on public.complaint_route_matrix from public, anon, authenticated;

notify pgrst, 'reload schema';

commit;
