-- Complaint approval, second version of the route.
--
--   1. Coordinator          reviews the complaint. The filer may edit until then.
--   2. Reporting manager    the filer's direct manager (level 1). Adds remarks, and
--                           may change the complaint value (the compensation).
--   3. Level approval       one manager in the filer's line, picked by the
--                           complaint value (complaint_approval_band):
--                           up to Rs 25,000 = level 2, to Rs 50,000 = level 3,
--                           above Rs 50,000 = level 4. Skipped when the line has
--                           no one above level 1.
--   4. Factory team         only when the complaint value is above Rs 50,000.
--                           Any one member of complaint_factory_member acts.
--   5. Accounts team        CN processing. A CN copy is needed to approve.
--                           Approving closes the complaint (status CLOSED).
--
-- There is one value on a complaint: complaints.amount. It is the compensation.
-- Whoever the complaint reaches may change it when they approve; the change is
-- written to complaint_edit_log and the later steps read the new value.
-- A reject at any stage needs a reason and ends the complaint (REJECTED).
-- Closed complaints stay visible to the accounts team and the Coordinators.
--
-- Complaints filed before this change that are already PENDING_* carry on at
-- the stage they are in. APPROVED complaints stay APPROVED.
-- Needs 20261127120000_complaint_coordinator_review.sql applied first.

-- ── Columns ───────────────────────────────────────────────────────────
alter table public.complaints
  add column if not exists cn_number text,
  add column if not exists cn_path text,
  add column if not exists closed_at timestamptz;
-- An earlier run of this file added a separate compensation column. The complaint amount is the value now.
alter table public.complaints drop column if exists compensation_value;

-- ── Statuses and stages ───────────────────────────────────────────────
alter table public.complaints drop constraint if exists complaints_status_check;
alter table public.complaints
  add constraint complaints_status_check
  check (status in (
    'REGISTERED', 'IN_REVIEW', 'RESOLVED', 'REJECTED', 'APPROVED',
    'PENDING_COORDINATOR', 'PENDING_MANAGER', 'PENDING_LEVEL', 'PENDING_FACTORY', 'PENDING_ACCOUNTS', 'CLOSED'
  ));

alter table public.complaint_approval drop constraint if exists complaint_approval_stage_check;
alter table public.complaint_approval
  add constraint complaint_approval_stage_check
  check (stage in ('COORDINATOR', 'MANAGER', 'LEVEL', 'FACTORY', 'ACCOUNTS'));

-- ── Factory team ──────────────────────────────────────────────────────
create table if not exists public.complaint_factory_member (
  profile_id uuid primary key references public.profiles (id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table public.complaint_factory_member enable row level security;
drop policy if exists "complaint_factory_member_select" on public.complaint_factory_member;
create policy "complaint_factory_member_select" on public.complaint_factory_member for select to authenticated using (true);
grant select on public.complaint_factory_member to authenticated;

create or replace function public.is_complaint_factory_member()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.complaint_factory_member m
    join public.profiles p on p.id = m.profile_id
    where m.profile_id = auth.uid() and p.status = 'ACTIVE'
  )
$$;
revoke all on function public.is_complaint_factory_member() from public;
grant execute on function public.is_complaint_factory_member() to authenticated;

-- A complaint value above this goes to the factory team after the level
-- approval. The portal shows the same figure in the decision form.
create or replace function public.complaint_factory_threshold()
returns numeric
language sql
immutable
as $$ select 50000::numeric $$;

-- ── Who can read a complaint ──────────────────────────────────────────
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
      or (p_status = 'PENDING_COORDINATOR' and public.is_complaint_coordinator())
      or (p_status = 'PENDING_FACTORY' and public.is_complaint_factory_member())
      or (p_status in ('PENDING_ACCOUNTS', 'CLOSED') and public.is_complaint_accounts_member())
      or (p_status = 'CLOSED' and public.is_complaint_coordinator())
      or public.complaint_acted_by_me(p_id)
$$;

-- Decisions are readable by everyone who can read the complaint, so the
-- stepper shows the whole trail to the accounts team and the Coordinators.
drop policy if exists "complaint_approval_select" on public.complaint_approval;
create policy "complaint_approval_select"
  on public.complaint_approval for select
  to authenticated
  using (
    approver_id = auth.uid()
    or public.can_manage_complaints()
    or exists (
      select 1 from public.complaints c
      where c.id = complaint_id
        and public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status)
    )
  );

-- ── CN copy upload ────────────────────────────────────────────────────
-- An accounts team member may add <complaint id>/cn-<name> to a complaint
-- that waits on the accounts team, and nothing else in the bucket.
create or replace function public.can_upload_complaint_cn(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  folder text := split_part(p_name, '/', 1);
  leaf text := split_part(p_name, '/', 2);
begin
  if folder !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     or leaf !~ '^cn-[A-Za-z0-9._-]+$'
     or split_part(p_name, '/', 3) <> '' then
    return false;
  end if;
  return public.is_complaint_accounts_member()
     and exists (select 1 from public.complaints c where c.id = folder::uuid and c.status = 'PENDING_ACCOUNTS');
end;
$$;
revoke all on function public.can_upload_complaint_cn(text) from public;
grant execute on function public.can_upload_complaint_cn(text) to authenticated;

drop policy if exists "complaint_docs_cn_insert" on storage.objects;
create policy "complaint_docs_cn_insert"
  on storage.objects for insert
  to authenticated
  with check (bucket_id = 'complaint-docs' and public.can_upload_complaint_cn(name));

-- ── Close date: CLOSED counts as closed ───────────────────────────────
create or replace function public.complaint_set_actual_close_date()
returns trigger
language plpgsql
as $$
begin
  if new.status in ('APPROVED', 'CLOSED', 'REJECTED', 'RESOLVED') then
    if new.actual_close_date is null then
      new.actual_close_date := (now() at time zone 'Asia/Kolkata')::date;
    end if;
  else
    new.actual_close_date := null;
  end if;
  return new;
end;
$$;

-- ── Routing: the manager at one level of the filer's line ─────────────
-- Level 1 is the filer's own reporting manager, level 2 that manager's
-- manager, and so on. A manager with no active login (or not an Admin) is
-- passed over, and the walk goes on. If the line is shorter than the level
-- asked for, the highest manager found is returned. No row when there is none.
create or replace function public.complaint_manager_at(p_filer uuid, p_wanted integer)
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
    step := step + 1;

    select p.id, p.name into person
    from public.profiles p
    where upper(trim(p.employee_id)) = next_code and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
    order by p.created_at
    limit 1;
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
revoke all on function public.complaint_manager_at(uuid, integer) from public, anon, authenticated;

-- ── Edit rights ───────────────────────────────────────────────────────
-- Filer: edits only while the Coordinator has the complaint and has not
-- decided. Approver: may change their own comment until the next approver
-- decides (manager, level approver or factory).
create or replace function public.complaint_edit_rights(p_complaint uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  last_decision public.complaint_approval%rowtype;
  decided integer;
  can_complaint boolean := false;
  can_comment boolean := false;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found then
    return jsonb_build_object('canEditComplaint', false, 'canEditComment', false);
  end if;

  select count(*) into decided from public.complaint_approval where complaint_id = c.id;

  can_complaint := c.filed_by = auth.uid()
    and public.can_manage_complaints()
    and c.status = 'PENDING_COORDINATOR'
    and decided = 0;

  select * into last_decision from public.complaint_approval
  where complaint_id = c.id order by decided_at desc limit 1;
  can_comment := found
    and last_decision.approver_id = auth.uid()
    and last_decision.decision = 'APPROVED'
    and last_decision.stage in ('MANAGER', 'LEVEL', 'FACTORY')
    and c.status in ('PENDING_LEVEL', 'PENDING_FACTORY', 'PENDING_ACCOUNTS');

  return jsonb_build_object(
    'canEditComplaint', can_complaint,
    'canEditComment', can_comment,
    'comment', case when can_comment then last_decision.reason end
  );
end;
$$;

-- ── Who a complaint waits on ──────────────────────────────────────────
-- A complaint at the manager step with no manager in the line (approver is
-- null) waits on a Super Admin.
create or replace function public.complaint_waits_on_me(p_status text, p_approver uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select (p_status = 'PENDING_COORDINATOR' and public.is_complaint_coordinator())
      or (p_status in ('PENDING_MANAGER', 'PENDING_LEVEL') and p_approver = auth.uid())
      or (p_status = 'PENDING_FACTORY' and public.is_complaint_factory_member())
      or (p_status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
      or (p_status = 'PENDING_MANAGER' and p_approver is null
          and exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE'))
$$;
revoke all on function public.complaint_waits_on_me(text, uuid) from public;
grant execute on function public.complaint_waits_on_me(text, uuid) to authenticated;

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
    'pending', (select count(*) from public.complaints c where public.complaint_waits_on_me(c.status, c.current_approver_id)),
    'hasHistory', exists (select 1 from public.complaint_approval a where a.approver_id = auth.uid())
  )
$$;

create or replace function public.my_complaint_approvals()
returns setof public.complaints
language sql
stable
security definer
set search_path = public
as $$
  select c.* from public.complaints c
  where public.complaint_waits_on_me(c.status, c.current_approver_id)
  order by c.created_at desc
$$;

-- ── Decisions ─────────────────────────────────────────────────────────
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
      from public.complaint_manager_at(c.filed_by, 1) m;
      next_status := 'PENDING_MANAGER';
      n_approver_id := r_id;
      n_approver_name := coalesce(r_name, 'Super Admin (no reporting manager found)');
      n_level := r_level;
      n_requested := null;

    elsif stage = 'MANAGER' then
      -- The level approver for this complaint value. Skipped when the line
      -- has no one above the manager who just decided.
      select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
      from public.complaint_manager_at(c.filed_by, wanted) m;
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

-- ── Approval bands: Rs 25,000 / Rs 50,000 → level 2 / 3 / 4 ───────
-- The bands read the complaint value (the compensation) at the reporting
-- manager step. Old bands are closed, not deleted. Skipped if they already match.
do $$
begin
  if not exists (
    select 1 from public.complaint_approval_band
    where is_active and min_amount = 50000.01 and max_amount is null and manager_level = 4
  ) then
    update public.complaint_approval_band set is_active = false, updated_at = now() where is_active;
    insert into public.complaint_approval_band (min_amount, max_amount, manager_level) values
      (0, 25000, 2),
      (25000.01, 50000, 3),
      (50000.01, null, 4);
  end if;
end $$;
