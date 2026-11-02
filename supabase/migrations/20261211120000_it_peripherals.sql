-- IT Peripherals Requisition ("ITR").
--
-- The same table and approval flow as the standalone it-peripherals.html page (DUROPLY APP
-- LAUNCHER, table DUROPLY.it_requisitions), rebuilt in this project. People are portal users
-- (public.profiles), so every user column here is a profile uuid. Status names are the HTML's.
--
-- Flow (status after each step):
--   Draft -> Submitted                       requester submits (for self or a colleague)
--   reporting manager approves               'Approved by Branch Manager'
--   IT Head approves                         'Approved by IT'
--   IT issues the peripheral                 'Issued'
--   Reject at the manager or IT step         'Rejected' (rejected_by_role says who)
--
-- Manager = the submitter's profiles.reporting_manager (an employee code), fixed at submit time.
-- IT Head = app_approval_routing rows with app_key 'it_peripherals', role_type 'IT'. The Super
-- Admin may also act at every step, but never approves their own request at the manager step.
--
-- Shared with Customer Requisition (20261210120000_customer_requisition.sql, must run first):
-- app_approval_routing, cvr_activity_log (app_key 'it_peripherals'), cvr_mail_outbox and the
-- cvr-notify Edge Function, cvr_is_superadmin(), cvr_manager_of(), cvr_queue_mail().
--
-- The table has no direct policy: only the security definer functions below read or write it.

-- ── table ───────────────────────────────────────────────────────────
create table if not exists public.it_requisitions (
  id bigint generated always as identity primary key,
  req_number text not null unique,
  status text not null default 'Draft',

  submitted_by uuid references public.profiles (id) on delete set null,
  raised_by_name text,
  raised_by_userid text,

  -- Request For: the submitter or a colleague. Details are copied from the profile on save.
  request_for_id uuid references public.profiles (id) on delete set null,
  requester_name text,
  requester_userid text,
  requester_designation text,
  requester_department text,
  requester_grade text,
  requester_branch text,

  req_date date not null default ((now() at time zone 'Asia/Kolkata')::date),
  justification text,
  peripherals jsonb not null default '[]'::jsonb,   -- [{ type, qty, spec }]
  attachments jsonb not null default '[]'::jsonb,   -- [{ name, size, b64 }]

  manager_id uuid references public.profiles (id) on delete set null,
  submitted_at timestamptz,

  bm_by uuid references public.profiles (id) on delete set null,
  bm_name text,
  bm_approved_at timestamptz,
  bm_remark text,
  bm_attachments jsonb not null default '[]'::jsonb,

  it_by uuid references public.profiles (id) on delete set null,
  it_name text,
  it_approved_at timestamptz,
  it_remark text,
  it_attachments jsonb not null default '[]'::jsonb,

  rejected_by_role text check (rejected_by_role is null or rejected_by_role in ('branch_manager', 'it_head')),
  rejected_at timestamptz,

  issued_at date,
  issued_by uuid references public.profiles (id) on delete set null,
  issued_by_name text,
  model_no text,
  prev_user text,
  purchase_date date,

  updated_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint itr_status_check check (
    status in ('Draft', 'Submitted', 'Approved by Branch Manager', 'Approved by IT', 'Rejected', 'Issued')
  )
);

create index if not exists idx_itr_submitted_by on public.it_requisitions (submitted_by, created_at desc);
create index if not exists idx_itr_request_for on public.it_requisitions (request_for_id, created_at desc);
create index if not exists idx_itr_manager on public.it_requisitions (manager_id, status);
create index if not exists idx_itr_status on public.it_requisitions (status, created_at desc);

drop trigger if exists itr_set_updated_at on public.it_requisitions;
create trigger itr_set_updated_at
  before update on public.it_requisitions
  for each row execute function public.set_updated_at();

alter table public.it_requisitions enable row level security;
-- No policies on purpose: only the functions below read or write this table.

-- ── activity log (cvr_activity_log, app_key 'it_peripherals') ───────
create or replace function public.itr_log_change()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  me record;
  v_fields text[];
  v_action text;
  v_skip text[] := array['updated_at', 'updated_by'];
begin
  select p.name, p.employee_id into me from public.profiles p where p.id = auth.uid();

  if tg_op = 'INSERT' then
    insert into public.cvr_activity_log (record_id, app_number, app_key, party_name, action, to_status, actor_user_id, actor_userid, actor_name)
    values (new.id, new.req_number, 'it_peripherals', new.requester_name, 'Created', new.status, auth.uid(), me.employee_id, me.name);
    return new;
  elsif tg_op = 'DELETE' then
    insert into public.cvr_activity_log (record_id, app_number, app_key, party_name, action, from_status, actor_user_id, actor_userid, actor_name)
    values (old.id, old.req_number, 'it_peripherals', old.requester_name, 'Deleted', old.status, auth.uid(), me.employee_id, me.name);
    return old;
  end if;

  select array_agg(n.key order by n.key) into v_fields
  from jsonb_each(to_jsonb(new)) n
  join jsonb_each(to_jsonb(old)) o on o.key = n.key
  where n.value is distinct from o.value and not (n.key = any (v_skip));
  if v_fields is null then return new; end if;

  v_action := case
    when new.status is distinct from old.status and new.status = 'Submitted' then 'Submitted'
    when new.status is distinct from old.status and new.status = 'Rejected' then 'Rejected'
    when new.status is distinct from old.status and new.status = 'Issued' then 'Issued'
    when new.status is distinct from old.status and new.status like 'Approved%' then 'Approved'
    when new.status is distinct from old.status then 'Status changed'
    else 'Edited'
  end;
  insert into public.cvr_activity_log (record_id, app_number, app_key, party_name, action, from_status, to_status, changed_fields, remarks, actor_user_id, actor_userid, actor_name)
  values (new.id, new.req_number, 'it_peripherals', new.requester_name, v_action,
          case when new.status is distinct from old.status then old.status end,
          case when new.status is distinct from old.status then new.status end,
          v_fields,
          coalesce(case when new.it_remark is distinct from old.it_remark then new.it_remark end,
                   case when new.bm_remark is distinct from old.bm_remark then new.bm_remark end),
          auth.uid(), me.employee_id, me.name);
  return new;
end;
$$;

drop trigger if exists itr_activity on public.it_requisitions;
create trigger itr_activity
  after insert or update or delete on public.it_requisitions
  for each row execute function public.itr_log_change();

-- ── helpers ─────────────────────────────────────────────────────────
-- Active IT Head rows of active people.
create or replace function public.itr_it_users()
returns setof uuid
language sql stable security definer set search_path = public
as $$
  select distinct r.user_id
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id and p.status = 'ACTIVE'
  where r.app_key = 'it_peripherals' and r.role_type = 'IT' and r.status = 'Active'
$$;

-- IT Head, or the Super Admin.
create or replace function public.itr_is_it(p_uid uuid default auth.uid())
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.cvr_is_superadmin() or exists (select 1 from public.itr_it_users() u where u = p_uid)
$$;

-- Who gets the IT step mails: the IT Heads, or the Super Admins when none is set up.
create or replace function public.itr_it_recipients()
returns uuid[]
language sql stable security definer set search_path = public
as $$
  select case
    when exists (select 1 from public.itr_it_users()) then array(select public.itr_it_users())
    else array(select p.id from public.profiles p where p.role = 'SUPERADMIN' and p.status = 'ACTIVE')
  end
$$;

-- May this person open the module? Super Admin, IT Head, anyone given the feature in Users,
-- and anyone a requisition is raised for or waits on.
create or replace function public.itr_can_use()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.itr_is_it()
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE' and p.permissions ? 'itPeripherals')
      or exists (select 1 from public.it_requisitions r where r.manager_id = auth.uid() or r.request_for_id = auth.uid() or r.bm_by = auth.uid())
$$;

-- May the caller see this requisition?
create or replace function public.itr_can_see(a public.it_requisitions)
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.itr_is_it()
      or a.submitted_by = auth.uid()
      or a.request_for_id = auth.uid()
      or a.manager_id = auth.uid()
      or a.bm_by = auth.uid()
$$;

-- What the caller may do with this requisition now.
create or replace function public.itr_actions(a public.it_requisitions)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  v_me uuid := auth.uid();
  v_sa boolean := public.cvr_is_superadmin();
  v_it boolean := public.itr_is_it();
  v_owner boolean := a.submitted_by = v_me;
  v_mgr boolean := (a.manager_id = v_me or v_sa) and a.submitted_by is distinct from v_me;
begin
  return jsonb_build_object(
    'edit', v_owner and a.status in ('Draft', 'Submitted'),
    'submit', v_owner and a.status = 'Draft',
    'delete', (v_owner or v_sa) and a.status = 'Draft',
    'managerDecide', v_mgr and a.status = 'Submitted',
    'itDecide', v_it and a.status = 'Approved by Branch Manager',
    'issue', v_it and a.status = 'Approved by IT',
    'managerRemark', a.bm_by is not null and (a.bm_by = v_me or v_sa),
    'itRemark', a.it_by is not null and (a.it_by = v_me or v_sa)
  );
end;
$$;

-- ITR-YYMM-0001: the next running number of this month.
create or replace function public.itr_next_number()
returns text
language plpgsql security definer set search_path = public
as $$
declare
  v_prefix text := 'ITR-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMM') || '-';
  v_last integer;
begin
  perform pg_advisory_xact_lock(hashtext('itr_req_number'));
  select max(nullif(regexp_replace(r.req_number, '^.*-', ''), '')::integer) into v_last
  from public.it_requisitions r where r.req_number like v_prefix || '%';
  return v_prefix || lpad((coalesce(v_last, 0) + 1)::text, 4, '0');
end;
$$;

-- Attachments as sent by the screen -> a clean array of { name, size, b64 }. At most 10 files, 5 MB each.
create or replace function public.itr_clean_docs(p jsonb)
returns jsonb
language plpgsql immutable set search_path = public
as $$
declare
  v jsonb;
begin
  if p is null or jsonb_typeof(p) <> 'array' then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(jsonb_build_object('name', btrim(e->>'name'), 'size', coalesce(e->>'size', ''), 'b64', e->>'b64')), '[]'::jsonb)
    into v
  from jsonb_array_elements(p) e
  where jsonb_typeof(e) = 'object' and nullif(btrim(e->>'name'), '') is not null and coalesce(e->>'b64', '') like 'data:%';
  if jsonb_array_length(v) > 10 then raise exception 'Attach at most 10 files.'; end if;
  if exists (select 1 from jsonb_array_elements(v) e where length(e->>'b64') > 7000000) then
    raise exception 'Each file must be 5 MB or smaller.';
  end if;
  return v;
end;
$$;

-- ── what the signed-in person may do ────────────────────────────────
create or replace function public.itr_access()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  me public.profiles;
  v_mgr uuid;
  v_sa boolean := public.cvr_is_superadmin();
  v_it boolean := public.itr_is_it();
begin
  select * into me from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE';
  if not found then raise exception 'Your account is not active.'; end if;
  v_mgr := public.cvr_manager_of(me.id);
  return jsonb_build_object(
    'canUse', public.itr_can_use(),
    'canRaise', v_sa or coalesce(me.permissions ? 'itPeripherals', false) or exists (select 1 from public.itr_it_users() u where u = me.id),
    'isSuperAdmin', v_sa,
    'isIT', v_it,
    'me', jsonb_build_object(
      'id', me.id, 'name', me.name, 'employeeId', me.employee_id, 'email', me.email,
      'designation', me.designation, 'department', me.department, 'grade', me.grade, 'branch', me.hr_branch
    ),
    'manager', (select jsonb_build_object('id', m.id, 'name', m.name, 'employeeId', m.employee_id) from public.profiles m where m.id = v_mgr),
    'itApproverCount', (select count(*) from public.itr_it_users()),
    'pending', (
      select count(*) from public.it_requisitions r
      where (r.status = 'Submitted' and r.submitted_by is distinct from me.id and (r.manager_id = me.id or v_sa))
         or (v_it and r.status in ('Approved by Branch Manager', 'Approved by IT'))
    )
  );
end;
$$;

-- Active colleagues of the same branch, for "Request For".
create or replace function public.itr_colleagues()
returns table (id uuid, name text, employee_id text, designation text, department text, grade text)
language sql stable security definer set search_path = public
as $$
  select p.id, p.name, p.employee_id, p.designation, p.department, p.grade
  from public.profiles p
  join public.profiles me on me.id = auth.uid()
  where public.itr_can_use()
    and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
    and p.id <> me.id
    and nullif(btrim(me.hr_branch), '') is not null
    and upper(btrim(p.hr_branch)) = upper(btrim(me.hr_branch))
  order by p.name
$$;

-- ── list and read ───────────────────────────────────────────────────
-- p_scope: 'mine'    raised by me or for me
--          'pending' waiting on me (manager step, or IT step for the IT Head)
--          'acted'   ones I approved or rejected as manager or IT Head
--          'all'     every requisition (IT Head and Super Admin only)
create or replace function public.itr_list(p_scope text default 'mine')
returns table (id bigint, req_number text, req_date date, status text, submitted_by uuid, raised_by_name text,
               raised_by_userid text, request_for_id uuid, requester_name text, requester_userid text,
               requester_branch text, peripherals jsonb, doc_count integer, created_at timestamptz,
               bm_approved_at timestamptz, it_approved_at timestamptz, issued_at date, rejected_by_role text)
language plpgsql stable security definer set search_path = public
as $$
declare
  v_me uuid := auth.uid();
  v_sa boolean := public.cvr_is_superadmin();
  v_it boolean := public.itr_is_it();
begin
  if not public.itr_can_use() then return; end if;
  return query
  select r.id, r.req_number, r.req_date, r.status, r.submitted_by, r.raised_by_name, r.raised_by_userid,
         r.request_for_id, r.requester_name, r.requester_userid, r.requester_branch, r.peripherals,
         (jsonb_array_length(r.attachments) + jsonb_array_length(r.bm_attachments) + jsonb_array_length(r.it_attachments))::integer,
         r.created_at, r.bm_approved_at, r.it_approved_at, r.issued_at, r.rejected_by_role
  from public.it_requisitions r
  where case p_scope
    when 'mine' then r.submitted_by = v_me or r.request_for_id = v_me
    when 'pending' then (r.status = 'Submitted' and r.submitted_by is distinct from v_me and (r.manager_id = v_me or v_sa))
                     or (v_it and r.status in ('Approved by Branch Manager', 'Approved by IT'))
    when 'acted' then r.bm_by = v_me or r.it_by = v_me or r.issued_by = v_me
    when 'all' then v_it
    else false
  end
  order by r.created_at desc;
end;
$$;

-- One requisition with what the caller may do with it. Null when the caller may not see it.
create or replace function public.itr_get(p_id bigint)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  a public.it_requisitions;
begin
  select * into a from public.it_requisitions where id = p_id;
  if not found or not public.itr_can_see(a) then return null; end if;
  return to_jsonb(a) || jsonb_build_object(
    'manager_name', (select m.name from public.profiles m where m.id = coalesce(a.manager_id, public.cvr_manager_of(a.submitted_by))),
    'actions', public.itr_actions(a)
  );
end;
$$;

-- ── save (draft or submit) ──────────────────────────────────────────
-- p: { request_for_id, req_date, justification, peripherals: [{type, qty, spec}], attachments: [{name, size, b64}] }
-- p_status: 'Draft' or 'Submitted'. Returns { id, reqNumber, mailId }.
-- Saving a Submitted requisition again (before the manager acts) starts the approval over.
create or replace function public.itr_save(p_id bigint, p jsonb, p_status text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  me public.profiles;
  who public.profiles;
  cur public.it_requisitions;
  v_id bigint := p_id;
  v_for uuid := nullif(btrim(coalesce(p->>'request_for_id', '')), '')::uuid;
  v_items jsonb;
  v_docs jsonb := public.itr_clean_docs(p->'attachments');
  v_just text := nullif(btrim(coalesce(p->>'justification', '')), '');
  v_date date := coalesce(nullif(p->>'req_date', '')::date, (now() at time zone 'Asia/Kolkata')::date);
  v_mgr uuid;
  v_mail uuid;
begin
  if not public.itr_can_use() then raise exception 'You have not been given access to IT Peripherals.'; end if;
  if p_status not in ('Draft', 'Submitted') then raise exception 'Unknown status.'; end if;
  select * into me from public.profiles where id = auth.uid() and status = 'ACTIVE';
  if not found then raise exception 'Your account is not active.'; end if;

  if p_id is not null then
    select * into cur from public.it_requisitions where id = p_id for update;
    if not found then raise exception 'Requisition not found.'; end if;
    if cur.submitted_by is distinct from me.id then raise exception 'You can edit only your own requisition.'; end if;
    if cur.status not in ('Draft', 'Submitted') then raise exception 'This requisition can no longer be edited (status: %).', cur.status; end if;
  end if;

  if v_for is null or v_for = me.id then
    who := me;
  else
    select * into who from public.profiles where id = v_for and status = 'ACTIVE';
    if not found then raise exception 'Pick an active employee under Request For.'; end if;
  end if;

  -- Peripheral rows: a type is needed; quantity 1 to 99.
  select coalesce(jsonb_agg(jsonb_build_object(
           'type', btrim(e->>'type'),
           'qty', case when coalesce(e->>'qty', '') ~ '^[0-9]{1,3}$' then (e->>'qty')::integer else 0 end,
           'spec', btrim(coalesce(e->>'spec', '')))), '[]'::jsonb)
    into v_items
  from jsonb_array_elements(case when jsonb_typeof(p->'peripherals') = 'array' then p->'peripherals' else '[]'::jsonb end) e
  where nullif(btrim(coalesce(e->>'type', '')), '') is not null;
  if exists (select 1 from jsonb_array_elements(v_items) e where (e->>'qty')::integer not between 1 and 99) then
    raise exception 'Quantity must be between 1 and 99.';
  end if;

  if p_status = 'Submitted' then
    if v_just is null then raise exception 'Please enter a justification.'; end if;
    if jsonb_array_length(v_items) = 0 then raise exception 'Add at least one peripheral item.'; end if;
    v_mgr := public.cvr_manager_of(me.id);
    if v_mgr is null then
      raise exception 'No active reporting manager is set on your profile, so this cannot be submitted. Ask the administrator to set it.';
    end if;
  end if;

  if p_id is null then
    insert into public.it_requisitions (req_number, submitted_by, updated_by)
    values (public.itr_next_number(), me.id, me.id)
    returning id into v_id;
  end if;

  -- Nobody has acted yet in Draft or Submitted, so the approval fields start empty.
  update public.it_requisitions r set
    status = p_status,
    updated_by = me.id,
    raised_by_name = me.name,
    raised_by_userid = me.employee_id,
    request_for_id = who.id,
    requester_name = who.name,
    requester_userid = who.employee_id,
    requester_designation = who.designation,
    requester_department = who.department,
    requester_grade = who.grade,
    requester_branch = coalesce(nullif(btrim(who.hr_branch), ''), me.hr_branch),
    req_date = v_date,
    justification = v_just,
    peripherals = v_items,
    attachments = v_docs,
    manager_id = v_mgr,
    submitted_at = case when p_status = 'Submitted' then now() end,
    bm_by = null, bm_name = null, bm_approved_at = null, bm_remark = null, bm_attachments = '[]'::jsonb,
    it_by = null, it_name = null, it_approved_at = null, it_remark = null, it_attachments = '[]'::jsonb,
    rejected_by_role = null, rejected_at = null
  where r.id = v_id
  returning * into cur;

  if p_status = 'Submitted' then
    v_mail := public.cvr_queue_mail(v_id, array[v_mgr],
      format('[Action Required] IT Peripherals Requisition %s submitted', cur.req_number),
      format(E'Dear Manager,\n\n%s has submitted IT Peripherals Requisition %s.\n\nRequest for: %s\nItems: %s\nJustification: %s\n\nPlease log in to the portal to approve or reject it.\n\n— Duroply Portal',
             coalesce(me.name, ''), cur.req_number, coalesce(cur.requester_name, '—'),
             (select string_agg((e->>'qty') || ' x ' || (e->>'type'), ', ') from jsonb_array_elements(cur.peripherals) e),
             coalesce(cur.justification, '—')));
  end if;
  return jsonb_build_object('id', v_id, 'reqNumber', cur.req_number, 'mailId', v_mail);
end;
$$;

-- ── approve / reject ────────────────────────────────────────────────
-- The step comes from the status: 'Submitted' = manager step, 'Approved by Branch Manager' = IT step.
-- p_action: 'approve' or 'reject' (a reason is required). Returns { status, mailId }.
create or replace function public.itr_decide(p_id bigint, p_action text, p_remark text default null, p_attachments jsonb default '[]'::jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  a public.it_requisitions;
  acts jsonb;
  me record;
  v_remark text := nullif(btrim(coalesce(p_remark, '')), '');
  v_docs jsonb := public.itr_clean_docs(p_attachments);
  v_status text;
  v_mail uuid;
begin
  if p_action not in ('approve', 'reject') then raise exception 'Unknown action.'; end if;
  if p_action = 'reject' and v_remark is null then raise exception 'Please enter a reason for rejection.'; end if;
  select * into a from public.it_requisitions where id = p_id for update;
  if not found then raise exception 'Requisition not found.'; end if;
  select p.name, p.employee_id into me from public.profiles p where p.id = auth.uid();
  acts := public.itr_actions(a);

  if a.status = 'Submitted' then
    if not coalesce((acts->>'managerDecide')::boolean, false) then raise exception 'Only the reporting manager can act at this step.'; end if;
    v_status := case p_action when 'approve' then 'Approved by Branch Manager' else 'Rejected' end;
    update public.it_requisitions set
      status = v_status, bm_by = auth.uid(), bm_name = me.name, bm_remark = v_remark, bm_attachments = v_docs,
      bm_approved_at = case when p_action = 'approve' then now() end,
      rejected_by_role = case when p_action = 'reject' then 'branch_manager' end,
      rejected_at = case when p_action = 'reject' then now() end,
      updated_by = auth.uid()
    where id = p_id;
    if p_action = 'approve' then
      v_mail := public.cvr_queue_mail(p_id, public.itr_it_recipients() || a.submitted_by,
        format('[Action Required] IT Peripherals Requisition %s approved by manager', a.req_number),
        format(E'Dear IT Team,\n\nIT Peripherals Requisition %s (for %s) has been approved by %s and now waits for IT approval.%s\n\nPlease log in to the portal to act.\n\n— Duroply Portal',
               a.req_number, coalesce(a.requester_name, '—'), coalesce(me.name, 'the manager'), coalesce(E'\n\nRemark: ' || v_remark, '')));
    else
      v_mail := public.cvr_queue_mail(p_id, array[a.submitted_by, a.request_for_id],
        format('IT Peripherals Requisition %s rejected by manager', a.req_number),
        format(E'Dear %s,\n\nIT Peripherals Requisition %s has been rejected by %s.\n\nReason: %s\n\n— Duroply Portal',
               coalesce(a.raised_by_name, 'Colleague'), a.req_number, coalesce(me.name, 'the manager'), v_remark));
    end if;

  elsif a.status = 'Approved by Branch Manager' then
    if not coalesce((acts->>'itDecide')::boolean, false) then raise exception 'Only the IT Head can act at this step.'; end if;
    v_status := case p_action when 'approve' then 'Approved by IT' else 'Rejected' end;
    update public.it_requisitions set
      status = v_status, it_by = auth.uid(), it_name = me.name, it_remark = v_remark, it_attachments = v_docs,
      it_approved_at = case when p_action = 'approve' then now() end,
      rejected_by_role = case when p_action = 'reject' then 'it_head' end,
      rejected_at = case when p_action = 'reject' then now() end,
      updated_by = auth.uid()
    where id = p_id;
    v_mail := public.cvr_queue_mail(p_id, array[a.submitted_by, a.request_for_id, a.manager_id],
      format('IT Peripherals Requisition %s %s by IT', a.req_number, case p_action when 'approve' then 'approved' else 'rejected' end),
      format(E'Dear %s,\n\nIT Peripherals Requisition %s has been %s by IT (%s).%s\n\n— Duroply Portal',
             coalesce(a.raised_by_name, 'Colleague'), a.req_number,
             case p_action when 'approve' then 'approved. IT will arrange the items' else 'rejected' end,
             coalesce(me.name, 'IT Head'), coalesce(E'\n\nRemark: ' || v_remark, '')));
  else
    raise exception 'This requisition is not waiting for an approval (status: %).', a.status;
  end if;

  return jsonb_build_object('status', v_status, 'mailId', v_mail);
end;
$$;

-- ── issue (IT) ──────────────────────────────────────────────────────
-- p: { issued_at, model_no, prev_user, purchase_date }
create or replace function public.itr_issue(p_id bigint, p jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  a public.it_requisitions;
  me record;
  v_mail uuid;
begin
  select * into a from public.it_requisitions where id = p_id for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if not coalesce((public.itr_actions(a)->>'issue')::boolean, false) then
    raise exception 'Only IT can issue, and only after IT approval.';
  end if;
  select pr.name into me from public.profiles pr where pr.id = auth.uid();
  update public.it_requisitions set
    status = 'Issued',
    issued_at = coalesce(nullif(p->>'issued_at', '')::date, (now() at time zone 'Asia/Kolkata')::date),
    model_no = nullif(btrim(coalesce(p->>'model_no', '')), ''),
    prev_user = nullif(btrim(coalesce(p->>'prev_user', '')), ''),
    purchase_date = nullif(p->>'purchase_date', '')::date,
    issued_by = auth.uid(), issued_by_name = me.name,
    updated_by = auth.uid()
  where id = p_id;
  v_mail := public.cvr_queue_mail(p_id, array[a.submitted_by, a.request_for_id],
    format('IT Peripherals Requisition %s issued', a.req_number),
    format(E'Dear %s,\n\nThe items of IT Peripherals Requisition %s have been issued by %s. Please collect them from the IT Department.\n\n— Duroply Portal',
           coalesce(a.requester_name, 'Colleague'), a.req_number, coalesce(me.name, 'IT')));
  return jsonb_build_object('status', 'Issued', 'mailId', v_mail);
end;
$$;

-- ── edit a remark after acting ──────────────────────────────────────
-- p_step: 'manager' or 'it'.
create or replace function public.itr_edit_remark(p_id bigint, p_step text, p_remark text)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  a public.it_requisitions;
  acts jsonb;
  v_remark text := nullif(btrim(coalesce(p_remark, '')), '');
begin
  select * into a from public.it_requisitions where id = p_id for update;
  if not found then raise exception 'Requisition not found.'; end if;
  acts := public.itr_actions(a);
  if p_step = 'manager' and coalesce((acts->>'managerRemark')::boolean, false) then
    if a.rejected_by_role = 'branch_manager' and v_remark is null then raise exception 'A rejection needs a reason.'; end if;
    update public.it_requisitions set bm_remark = v_remark, updated_by = auth.uid() where id = p_id;
  elsif p_step = 'it' and coalesce((acts->>'itRemark')::boolean, false) then
    if a.rejected_by_role = 'it_head' and v_remark is null then raise exception 'A rejection needs a reason.'; end if;
    update public.it_requisitions set it_remark = v_remark, updated_by = auth.uid() where id = p_id;
  else
    raise exception 'You cannot change this remark.';
  end if;
end;
$$;

-- ── delete, history ─────────────────────────────────────────────────
create or replace function public.itr_delete(p_id bigint)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  a public.it_requisitions;
begin
  select * into a from public.it_requisitions where id = p_id for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if not coalesce((public.itr_actions(a)->>'delete')::boolean, false) then
    raise exception 'Only a Draft can be deleted, by the person who raised it.';
  end if;
  delete from public.it_requisitions where id = p_id;
end;
$$;

create or replace function public.itr_history(p_id bigint)
returns setof public.cvr_activity_log
language sql stable security definer set search_path = public
as $$
  select l.* from public.cvr_activity_log l
  where public.itr_is_it() and l.app_key = 'it_peripherals' and l.record_id = p_id
  order by l.created_at desc
  limit 200
$$;

-- ── IT Heads (app_approval_routing), Super Admin only ───────────────
create or replace function public.itr_routing_list()
returns table (id bigint, status text, user_id uuid, name text, employee_id text, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
  select r.id, r.status, r.user_id, p.name, p.employee_id, r.created_at
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id
  where public.cvr_is_superadmin() and r.app_key = 'it_peripherals' and r.role_type = 'IT'
  order by p.name
$$;

create or replace function public.itr_people()
returns table (id uuid, name text, employee_id text, designation text)
language sql stable security definer set search_path = public
as $$
  select p.id, p.name, p.employee_id, p.designation
  from public.profiles p
  where public.cvr_is_superadmin() and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
  order by p.name
$$;

create or replace function public.itr_routing_add(p_user uuid)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change IT Heads.'; end if;
  if not exists (select 1 from public.profiles p where p.id = p_user and p.status = 'ACTIVE') then raise exception 'Pick an active employee.'; end if;
  insert into public.app_approval_routing (app_key, role_type, user_id, level, status)
  values ('it_peripherals', 'IT', p_user, 0, 'Active')
  on conflict (app_key, role_type, user_id, level, coalesce(branch_id, -1)) do update set status = 'Active';
end;
$$;

create or replace function public.itr_routing_set_status(p_id bigint, p_status text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change IT Heads.'; end if;
  if p_status not in ('Active', 'Inactive') then raise exception 'Unknown status.'; end if;
  update public.app_approval_routing set status = p_status where id = p_id and app_key = 'it_peripherals';
end;
$$;

create or replace function public.itr_routing_remove(p_id bigint)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change IT Heads.'; end if;
  delete from public.app_approval_routing where id = p_id and app_key = 'it_peripherals';
end;
$$;

-- ── grants ──────────────────────────────────────────────────────────
do $$
declare
  f text;
begin
  foreach f in array array[
    'itr_log_change()', 'itr_it_users()', 'itr_is_it(uuid)', 'itr_it_recipients()', 'itr_can_use()',
    'itr_can_see(public.it_requisitions)', 'itr_actions(public.it_requisitions)', 'itr_next_number()', 'itr_clean_docs(jsonb)',
    'itr_access()', 'itr_colleagues()', 'itr_list(text)', 'itr_get(bigint)', 'itr_save(bigint, jsonb, text)',
    'itr_decide(bigint, text, text, jsonb)', 'itr_issue(bigint, jsonb)', 'itr_edit_remark(bigint, text, text)',
    'itr_delete(bigint)', 'itr_history(bigint)', 'itr_routing_list()', 'itr_people()', 'itr_routing_add(uuid)',
    'itr_routing_set_status(bigint, text)', 'itr_routing_remove(bigint)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
  end loop;
  -- Internal helpers stay closed; the screen calls only these.
  foreach f in array array[
    'itr_access()', 'itr_colleagues()', 'itr_list(text)', 'itr_get(bigint)', 'itr_save(bigint, jsonb, text)',
    'itr_decide(bigint, text, text, jsonb)', 'itr_issue(bigint, jsonb)', 'itr_edit_remark(bigint, text, text)',
    'itr_delete(bigint)', 'itr_history(bigint)', 'itr_routing_list()', 'itr_people()', 'itr_routing_add(uuid)',
    'itr_routing_set_status(bigint, text)', 'itr_routing_remove(bigint)'
  ] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end;
$$;
