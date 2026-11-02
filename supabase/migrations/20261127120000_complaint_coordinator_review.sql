

-- ── Status, stage and the Coordinator team ───────────────────────────
alter table public.complaints drop constraint if exists complaints_status_check;
alter table public.complaints
  add constraint complaints_status_check
  check (status in ('REGISTERED', 'IN_REVIEW', 'RESOLVED', 'REJECTED', 'PENDING_COORDINATOR', 'PENDING_MANAGER', 'PENDING_ACCOUNTS', 'APPROVED'));

alter table public.complaint_approval drop constraint if exists complaint_approval_stage_check;
alter table public.complaint_approval
  add constraint complaint_approval_stage_check
  check (stage in ('COORDINATOR', 'MANAGER', 'ACCOUNTS'));

create table if not exists public.complaint_coordinator_member (
  profile_id uuid primary key references public.profiles (id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table public.complaint_coordinator_member enable row level security;
drop policy if exists "complaint_coordinator_member_select" on public.complaint_coordinator_member;
create policy "complaint_coordinator_member_select" on public.complaint_coordinator_member for select to authenticated using (true);
grant select on public.complaint_coordinator_member to authenticated;

create or replace function public.is_complaint_coordinator()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.complaint_coordinator_member m
    join public.profiles p on p.id = m.profile_id
    where m.profile_id = auth.uid() and p.status = 'ACTIVE'
  )
$$;
revoke all on function public.is_complaint_coordinator() from public;
grant execute on function public.is_complaint_coordinator() to authenticated;

-- ── Who can read a complaint: add the Coordinator while it waits on them ──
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
      or (p_status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
      or public.complaint_acted_by_me(p_id)
$$;

-- ── Filing: the complaint goes to the Coordinator, with no route yet ──
create or replace function public.complaint_set_route()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status <> 'REGISTERED' then return new; end if;
  new.status := 'PENDING_COORDINATOR';
  new.current_approver_id := null;
  new.current_approver_name := 'Complaint Coordinator';
  new.manager_level := null;
  new.requested_level := null;
  return new;
end;
$$;

-- ── Edit rights: the filer edits only while the Coordinator has it ────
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
    and last_decision.stage = 'MANAGER'
    and c.status = 'PENDING_ACCOUNTS';

  return jsonb_build_object(
    'canEditComplaint', can_complaint,
    'canEditComment', can_comment,
    'comment', case when can_comment then last_decision.reason end
  );
end;
$$;

-- ── Filer edit: same as before, without the re-route ──────────────────
-- The route is set at Coordinator approval, so a new amount needs no re-route.
create or replace function public.complaint_update(p_id uuid, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  rights jsonb := public.complaint_edit_rights(p_id);
  editor text;
  today date := (now() at time zone 'Asia/Kolkata')::date;
  folder text := p_id::text || '/';
  new_amount numeric := coalesce((p ->> 'amount')::numeric, 0);
  new_remarks text := nullif(trim(coalesce(p ->> 'remarks', '')), '');
  new_visit boolean := coalesce((p ->> 'physical_visit')::boolean, false);
  new_visit_date date := nullif(p ->> 'physical_visit_date', '')::date;
  new_invoice text := p ->> 'invoice_path';
  new_photos text[];
  new_extras text[];
  new_lines jsonb;
  line_changes jsonb := '[]'::jsonb;
  changes jsonb := '{}'::jsonb;
  d record;
  old_line jsonb;
  merged jsonb;
  i integer;
  q numeric;
  nat1 text;
  nat2 text;
  f text;
begin
  if not coalesce((rights ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once the Complaint Coordinator has reviewed it.';
  end if;

  select * into c from public.complaints where id = p_id for update;
  rights := public.complaint_edit_rights(p_id);
  if not coalesce((rights ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once the Complaint Coordinator has reviewed it.';
  end if;

  select name into editor from public.profiles where id = auth.uid();

  if new_amount <= 0 then
    raise exception 'Enter the complaint amount.';
  end if;
  if new_visit then
    if new_visit_date is null then raise exception 'Enter the physical visit date.'; end if;
    if new_visit_date > today then raise exception 'The physical visit date cannot be in the future.'; end if;
  else
    new_visit_date := null;
  end if;

  select array(select jsonb_array_elements_text(coalesce(p -> 'photo_paths', '[]'::jsonb))) into new_photos;
  select array(select jsonb_array_elements_text(coalesce(p -> 'extra_paths', '[]'::jsonb))) into new_extras;
  if cardinality(new_photos) = 0 then
    raise exception 'Attach at least one site photograph.';
  end if;
  foreach f in array (array[new_invoice] || new_photos || new_extras) loop
    if f is null
       or left(f, length(folder)) <> folder
       or not exists (select 1 from storage.objects where bucket_id = 'complaint-docs' and name = f) then
      raise exception 'Upload the files again.';
    end if;
  end loop;

  new_lines := c.lines;
  for d in
    select * from jsonb_to_recordset(coalesce(p -> 'line_defects', '[]'::jsonb))
      as x(idx integer, qty_defective numeric, primary_nature text, secondary_nature text)
  loop
    i := d.idx;
    if i is null or i < 0 or i >= jsonb_array_length(c.lines) then
      raise exception 'A product line was not found.';
    end if;
    old_line := c.lines -> i;
    q := d.qty_defective;
    nat1 := nullif(trim(coalesce(d.primary_nature, '')), '');
    nat2 := nullif(trim(coalesce(d.secondary_nature, '')), '');
    if q is null or q <= 0 or q <> trunc(q) then
      raise exception 'Enter a whole defective quantity above zero on every product line.';
    end if;
    if (old_line ->> 'quantity') is not null and q > (old_line ->> 'quantity')::numeric then
      raise exception 'Defective quantity cannot be more than the quantity supplied.';
    end if;
    if nat1 is null then
      raise exception 'Select the primary nature on every product line.';
    end if;
    merged := old_line || jsonb_build_object('qty_defective', q, 'primary_nature', nat1, 'secondary_nature', nat2);
    new_lines := jsonb_set(new_lines, array[i::text], merged);
    if merged is distinct from old_line then
      line_changes := line_changes || jsonb_build_array(jsonb_build_object(
        'item', old_line ->> 'item_name',
        'qty_defective', jsonb_build_object('from', old_line -> 'qty_defective', 'to', q),
        'primary_nature', jsonb_build_object('from', old_line -> 'primary_nature', 'to', nat1),
        'secondary_nature', jsonb_build_object('from', old_line -> 'secondary_nature', 'to', nat2)));
    end if;
  end loop;

  if new_amount is distinct from c.amount then
    changes := changes || jsonb_build_object('amount', jsonb_build_object('from', c.amount, 'to', new_amount));
  end if;
  if new_remarks is distinct from c.remarks then
    changes := changes || jsonb_build_object('remarks', jsonb_build_object('from', c.remarks, 'to', new_remarks));
  end if;
  if new_visit is distinct from c.physical_visit or new_visit_date is distinct from c.physical_visit_date then
    changes := changes || jsonb_build_object('physical_visit', jsonb_build_object(
      'from', jsonb_build_object('visit', c.physical_visit, 'date', c.physical_visit_date),
      'to', jsonb_build_object('visit', new_visit, 'date', new_visit_date)));
  end if;
  if jsonb_array_length(line_changes) > 0 then
    changes := changes || jsonb_build_object('lines', line_changes);
  end if;
  if new_invoice is distinct from c.invoice_path then
    changes := changes || jsonb_build_object('invoice_copy', 'replaced');
  end if;
  if new_photos is distinct from c.photo_paths then
    changes := changes || jsonb_build_object('photos', jsonb_build_object('from', cardinality(c.photo_paths), 'to', cardinality(new_photos)));
  end if;
  if new_extras is distinct from c.extra_paths then
    changes := changes || jsonb_build_object('documents', jsonb_build_object('from', cardinality(c.extra_paths), 'to', cardinality(new_extras)));
  end if;

  if changes = '{}'::jsonb then
    return jsonb_build_object('changed', false, 'complaintNo', c.complaint_no, 'version', c.version);
  end if;

  update public.complaints
  set amount = new_amount,
      remarks = new_remarks,
      physical_visit = new_visit,
      physical_visit_date = new_visit_date,
      lines = new_lines,
      invoice_path = new_invoice,
      photo_paths = new_photos,
      extra_paths = new_extras,
      version = version + 1,
      edited_at = now(),
      edited_by_name = editor
  where id = c.id;

  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMPLAINT', auth.uid(), editor, c.version + 1, changes);

  return (
    select jsonb_build_object(
      'changed', true, 'complaintNo', x.complaint_no, 'version', x.version, 'status', x.status,
      'waitingOn', x.current_approver_name, 'rerouted', false)
    from public.complaints x where x.id = c.id
  );
end;
$$;
revoke all on function public.complaint_update(uuid, jsonb) from public;
grant execute on function public.complaint_update(uuid, jsonb) to authenticated;

-- ── Decisions: the Coordinator stage ──────────────────────────────────
-- Coordinator approve: derive the approval authority from the amount now.
-- No manager in the line, or no matching band: straight to the accounts team.
-- Any reject, at any stage: REJECTED, the reason goes to the filer, nothing moves on.
drop function if exists public.complaint_decide(uuid, uuid, text, text, integer);
create or replace function public.complaint_decide(p_actor uuid, p_complaint uuid, p_decision text, p_reason text, p_version integer default null)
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
  next_status text;
  r_approver_id uuid;
  r_approver_name text;
  r_manager_level integer;
  r_requested_level integer;
  wanted integer;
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
  elsif c.status = 'PENDING_ACCOUNTS' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_accounts_member m where m.profile_id = p_actor) then
      raise exception 'Only the accounts team can act on this complaint.';
    end if;
    stage := 'ACCOUNTS';
  else
    raise exception 'This complaint is not waiting for approval.';
  end if;

  insert into public.complaint_approval (complaint_id, stage, manager_level, approver_id, approver_name, decision, reason)
  values (c.id, stage, case when stage = 'MANAGER' then c.manager_level end, p_actor, actor.name, p_decision, reason);

  if p_decision = 'REJECTED' then
    next_status := 'REJECTED';
    update public.complaints
      set status = next_status, rejection_reason = reason, current_approver_id = null, current_approver_name = null
      where id = c.id;
  elsif stage = 'COORDINATOR' then
    select approver_id, approver_name, manager_level, requested_level
      into r_approver_id, r_approver_name, r_manager_level, r_requested_level
    from public.complaint_route(c.filed_by, c.amount);
    if r_approver_id is not null then
      next_status := 'PENDING_MANAGER';
      update public.complaints
        set status = next_status, current_approver_id = r_approver_id, current_approver_name = r_approver_name,
            manager_level = r_manager_level, requested_level = r_requested_level
        where id = c.id;
    else
      select b.manager_level into wanted
      from public.complaint_approval_band b
      where b.is_active and c.amount >= b.min_amount and (b.max_amount is null or c.amount <= b.max_amount)
      order by b.min_amount desc limit 1;
      next_status := 'PENDING_ACCOUNTS';
      update public.complaints
        set status = next_status, current_approver_id = null, current_approver_name = 'Accounts team',
            manager_level = null, requested_level = wanted
        where id = c.id;
    end if;
  elsif stage = 'MANAGER' then
    next_status := 'PENDING_ACCOUNTS';
    update public.complaints
      set status = next_status, current_approver_id = null, current_approver_name = 'Accounts team'
      where id = c.id;
  else
    next_status := 'APPROVED';
    update public.complaints
      set status = next_status, approved_at = now(), current_approver_id = null, current_approver_name = null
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
revoke all on function public.complaint_decide(uuid, uuid, text, text, integer) from public, anon, authenticated;

-- ── What the signed-in person sees ────────────────────────────────────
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
    'pending', (
      select count(*) from public.complaints c
      where (c.status = 'PENDING_COORDINATOR' and public.is_complaint_coordinator())
         or (c.status = 'PENDING_MANAGER' and c.current_approver_id = auth.uid())
         or (c.status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
    ),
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
  where (c.status = 'PENDING_COORDINATOR' and public.is_complaint_coordinator())
     or (c.status = 'PENDING_MANAGER' and c.current_approver_id = auth.uid())
     or (c.status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
  order by c.created_at desc
$$;

-- ── Amount bands: Rs 25,000 / Rs 50,000 ───────────────────────────────
-- Old bands are closed, not deleted (same as the settings page does).
-- Level 1 = RM / AGM, level 2 = VP / AVP, level 3 = MD. If the reporting
-- line is shorter than the level asked for, the highest manager that exists
-- gets it, as before. Skipped if the bands already match.
do $$
begin
  if not exists (
    select 1 from public.complaint_approval_band
    where is_active and min_amount = 25000.01 and max_amount = 50000 and manager_level = 2
  ) then
    update public.complaint_approval_band set is_active = false, updated_at = now() where is_active;
    insert into public.complaint_approval_band (min_amount, max_amount, manager_level) values
      (0, 25000, 1),
      (25000.01, 50000, 2),
      (50000.01, null, 3);
  end if;
end $$;
