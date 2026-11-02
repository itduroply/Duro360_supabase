-- Complaint edit.
--
-- Who may edit what, and when:
--
--   The filer   may edit the complaint until the first approver has made a
--               decision on it. Dealer, invoice and selling branch are fixed:
--               the product lines and the approver come from them. To change
--               those, cancel and file a new complaint.
--   An approver who approved and sent the complaint on may edit only their
--               own comment, until the next approver has decided.
--
-- Everything else is locked. Every edit is written to complaint_edit_log with
-- the old and the new value. Each edit raises complaints.version; a decision
-- made on an older version is refused, so nobody approves a complaint they
-- have not seen in its latest form.
--
-- A new amount can change the manager level. As no decision exists yet when
-- the filer edits, the complaint is simply routed again, as at filing.
--
-- Needs 20261124120000_complaint_register_details.sql applied first.

alter table public.complaints
  add column if not exists version integer not null default 1,
  add column if not exists edited_at timestamptz,
  add column if not exists edited_by_name text;

create table if not exists public.complaint_edit_log (
  id uuid primary key default gen_random_uuid(),
  complaint_id uuid not null references public.complaints (id) on delete cascade,
  -- COMPLAINT: the filer edited the complaint. COMMENT: an approver edited their comment.
  kind text not null check (kind in ('COMPLAINT', 'COMMENT')),
  editor_id uuid references public.profiles (id) on delete set null,
  editor_name text,
  version integer not null,
  changes jsonb not null default '{}'::jsonb,
  edited_at timestamptz not null default now()
);
create index if not exists idx_complaint_edit_log_complaint on public.complaint_edit_log (complaint_id, edited_at);

alter table public.complaint_edit_log enable row level security;
drop policy if exists "complaint_edit_log_select" on public.complaint_edit_log;
-- Whoever can read the complaint (its own row policy applies here) can read its edits.
create policy "complaint_edit_log_select"
  on public.complaint_edit_log for select
  to authenticated
  using (exists (select 1 from public.complaints c where c.id = complaint_id));
grant select on public.complaint_edit_log to authenticated;

-- ── What may the signed-in person edit on this complaint? ─────────────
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

  -- Filer: no approver has decided yet.
  can_complaint := c.filed_by = auth.uid()
    and public.can_manage_complaints()
    and c.status in ('PENDING_MANAGER', 'PENDING_ACCOUNTS')
    and decided = 0;

  -- Approver: their approval is the latest decision and the complaint is
  -- still waiting on the next approver.
  select * into last_decision from public.complaint_approval
  where complaint_id = c.id order by decided_at desc limit 1;
  can_comment := found
    and last_decision.approver_id = auth.uid()
    and last_decision.decision = 'APPROVED'
    and c.status = 'PENDING_ACCOUNTS';

  return jsonb_build_object(
    'canEditComplaint', can_complaint,
    'canEditComment', can_comment,
    'comment', case when can_comment then last_decision.reason end
  );
end;
$$;

-- ── Filer edits the complaint ─────────────────────────────────────────
-- p: { amount, remarks, physical_visit, physical_visit_date,
--      line_defects: [{ idx, qty_defective, primary_nature, secondary_nature }],
--      invoice_path, photo_paths, extra_paths }
-- Lines are matched by their position in complaints.lines.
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
  r_approver_id uuid;
  r_approver_name text;
  r_manager_level integer;
  r_requested_level integer;
  wanted integer;
  moved boolean := false;
  f text;
begin
  if not coalesce((rights ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once an approver has decided on it.';
  end if;

  select * into c from public.complaints where id = p_id for update;
  -- Locked row: check again, an approver may have decided a moment ago.
  rights := public.complaint_edit_rights(p_id);
  if not coalesce((rights ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once an approver has decided on it.';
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

  -- Files: every path must be in this complaint's folder and really uploaded.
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

  -- Product lines: the same lines, with new defect details.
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

  -- The change list kept in the log.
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

  -- A new amount can need a different manager: route it again, as at filing.
  if new_amount is distinct from c.amount then
    select approver_id, approver_name, manager_level, requested_level
      into r_approver_id, r_approver_name, r_manager_level, r_requested_level
    from public.complaint_route(c.filed_by, new_amount);
    if r_approver_id is not null then
      update public.complaints
      set status = 'PENDING_MANAGER', current_approver_id = r_approver_id, current_approver_name = r_approver_name,
          manager_level = r_manager_level, requested_level = r_requested_level
      where id = c.id;
    else
      select b.manager_level into wanted
      from public.complaint_approval_band b
      where b.is_active and new_amount >= b.min_amount and (b.max_amount is null or new_amount <= b.max_amount)
      order by b.min_amount desc limit 1;
      update public.complaints
      set status = 'PENDING_ACCOUNTS', current_approver_id = null, current_approver_name = 'Accounts team',
          manager_level = null, requested_level = wanted
      where id = c.id;
    end if;
    moved := (select current_approver_id is distinct from c.current_approver_id or status is distinct from c.status
              from public.complaints where id = c.id);
  end if;

  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMPLAINT', auth.uid(), editor, c.version + 1, changes);

  return (
    select jsonb_build_object(
      'changed', true, 'complaintNo', x.complaint_no, 'version', x.version, 'status', x.status,
      'waitingOn', x.current_approver_name, 'rerouted', moved)
    from public.complaints x where x.id = c.id
  );
end;
$$;

-- ── Approver edits their own comment ──────────────────────────────────
create or replace function public.complaint_edit_comment(p_complaint uuid, p_comment text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  rights jsonb;
  decision_id uuid;
  old_comment text;
  new_comment text := nullif(trim(coalesce(p_comment, '')), '');
  editor text;
begin
  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;

  rights := public.complaint_edit_rights(p_complaint);
  if not coalesce((rights ->> 'canEditComment')::boolean, false) then
    raise exception 'Your comment can no longer be edited. It is locked once the next approver has decided.';
  end if;
  if length(coalesce(new_comment, '')) > 2000 then
    raise exception 'The comment is too long (2000 characters at most).';
  end if;

  select a.id, a.reason into decision_id, old_comment
  from public.complaint_approval a
  where a.complaint_id = c.id and a.approver_id = auth.uid() and a.decision = 'APPROVED'
  order by a.decided_at desc limit 1;

  if new_comment is not distinct from old_comment then
    return jsonb_build_object('changed', false, 'version', c.version);
  end if;

  select name into editor from public.profiles where id = auth.uid();

  update public.complaint_approval set reason = new_comment where id = decision_id;
  update public.complaints set version = version + 1, edited_at = now(), edited_by_name = editor where id = c.id;
  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMMENT', auth.uid(), editor, c.version + 1,
          jsonb_build_object('comment', jsonb_build_object('from', old_comment, 'to', new_comment)));

  return jsonb_build_object('changed', true, 'version', c.version + 1);
end;
$$;

revoke all on function public.complaint_edit_rights(uuid) from public;
revoke all on function public.complaint_update(uuid, jsonb) from public;
revoke all on function public.complaint_edit_comment(uuid, text) from public;
grant execute on function public.complaint_edit_rights(uuid) to authenticated;
grant execute on function public.complaint_update(uuid, jsonb) to authenticated;
grant execute on function public.complaint_edit_comment(uuid, text) to authenticated;

-- ── Decisions: refuse a stale view ────────────────────────────────────
-- Same as before, plus p_version. When the caller sends the version it saw
-- and the complaint has been edited since, the decision is refused.
drop function if exists public.complaint_decide(uuid, uuid, text, text);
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

  if c.status = 'PENDING_MANAGER' then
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
