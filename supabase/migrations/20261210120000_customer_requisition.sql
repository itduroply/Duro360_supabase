-- Customer Requisition (Customer / Vendor requisition, "CVR").
--
-- The same tables and approval flow as the standalone Cust-Ven-C.html page used in the
-- DUROPLY APP LAUNCHER project, rebuilt in this project. People are portal users
-- (public.profiles), so every user column here is a profile uuid.
--
-- Flow (status after each step):
--   Draft -> Submitted                      requester submits
--   Accounts layers (levels 1, 2 ...)      'Accounts L<n> Approved' between layers, 'ACC-L1 Approved' after the last
--   MIS level 1                             'MIS-L1 Approved'
--   VP                                      'VP Approved'
--   MIS level 2 (optional)                  'MIS-L2 Approved'
--   MIS level 3 (optional)                  'MIS-L3 Approved'
--   EDP, with the ERP Code                  'Complete'   (EDP may complete right after VP / MIS-L2 / MIS-L3)
--   Disapprove at any step                  back to 'Draft'
--
-- Who acts at each step: app_approval_routing (app_key 'customer_requisition'). role_type is the
-- department (Accounts, MIS, VP, EDP). level 0 = acts at every level of that department; level n =
-- acts at level n only. Customer requests carry no branch, so only rows with an empty branch_id count.
--
-- The tables have no direct policy: only the security definer functions below read or write them.

-- ── tables ──────────────────────────────────────────────────────────
create table if not exists public.cvr_applications (
  id bigint generated always as identity primary key,
  app_number text not null unique,
  status text not null default 'Draft',
  submitted_by_user_id uuid references public.profiles (id) on delete set null,
  updated_by_user_id uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  submitted_at timestamptz,
  current_level integer,

  party_type text not null default 'Customer',
  enterprise_type text,
  category text,
  party_name text,
  constitution text,
  constitution_other text,
  selling_branch_id text,
  dealership_area text,
  dealership_state text,
  zone text,
  market_name text,
  cluster_name text,
  type_of_city text,
  billing_addr1 text,
  billing_addr2 text,
  billing_addr3 text,
  billing_city text,
  billing_state text,
  billing_pin text,
  contact_person text,
  email text,
  mobile text,
  alt_mobile text,
  whatsapp text,
  gst_type text,
  gst_status text,
  vendor_gst_category text,
  gst_no text,
  gst_state text,
  pan text,
  tds_type text,
  tds_section text,
  dealer_code text,
  payment_terms_type text,
  credit_limit numeric not null default 0,
  credit_days integer not null default 0,
  sales_person_id text,
  msme_registered text,
  msme_category text,
  udyam_no text,
  udyam_date date,
  biz_nature text,
  biz_date date,
  biz_year text,
  godown_area numeric,
  shop_type text,
  godown_type text,
  residence_type text,
  expected_business integer,
  payment_terms text,
  capacity_invest integer,
  total_invest integer,
  convicted text,
  remarks text,
  exp_brand_duro boolean not null default false,
  exp_brand_tower boolean not null default false,
  exp_brand_ntd boolean not null default false,
  exp_brand_other boolean not null default false,
  exp_brand_other_name text,

  proprietors jsonb not null default '[]'::jsonb,
  signatories jsonb not null default '[]'::jsonb,
  bank_details jsonb not null default '[]'::jsonb,
  other_brands jsonb not null default '[]'::jsonb,
  stockists jsonb not null default '[]'::jsonb,
  cheques jsonb not null default '[]'::jsonb,
  ref_details jsonb not null default '[]'::jsonb,
  shipping_addresses jsonb not null default '[]'::jsonb,
  office_use jsonb,

  pan_image_b64 text,
  pan_image_name text,
  gst_image_b64 text,
  gst_image_name text,
  aadhaar_image_b64 text,
  aadhaar_image_name text,
  msme_image_b64 text,
  msme_image_name text,
  msme_cert_image_b64 text,
  msme_cert_image_name text,
  kyc_aadhar_image_b64 text,
  kyc_aadhar_image_name text,
  kyc_other1_image_b64 text,
  kyc_other1_image_name text,
  kyc_other2_image_b64 text,
  kyc_other2_image_name text,

  erp_code text check (erp_code is null or erp_code ~ '^[A-Z0-9]{1,10}$'),
  vendor_code text,
  vendor_group text,
  associated_employee_id uuid references public.profiles (id) on delete set null,
  accounts_approved_by uuid references public.profiles (id) on delete set null,
  accounts_approved_at timestamptz,
  accounts_remarks text,
  edp_completed_by uuid references public.profiles (id) on delete set null,
  edp_completed_at timestamptz,

  constraint cvr_status_check check (
    status in ('Draft', 'New', 'Submitted', 'ACC-L1 Approved', 'MIS-L1 Approved', 'VP Approved',
               'MIS-L2 Approved', 'MIS-L3 Approved', 'Complete', 'Disapproved')
    or status ~ '^Accounts L[0-9]+ Approved$'
  )
);

create index if not exists idx_cvr_submitted_by on public.cvr_applications (submitted_by_user_id, created_at desc);
create index if not exists idx_cvr_status on public.cvr_applications (status, created_at desc);
create index if not exists idx_cvr_created on public.cvr_applications (created_at desc);

drop trigger if exists cvr_set_updated_at on public.cvr_applications;
create trigger cvr_set_updated_at
  before update on public.cvr_applications
  for each row execute function public.set_updated_at();

create table if not exists public.app_approval_routing (
  id bigint generated always as identity primary key,
  app_key text not null,
  role_type text not null,
  user_id uuid not null references public.profiles (id) on delete cascade,
  status text not null default 'Active' check (status in ('Active', 'Inactive')),
  level integer not null default 0 check (level >= 0),
  branch_id smallint,
  created_at timestamptz not null default now()
);
create index if not exists idx_app_routing_app on public.app_approval_routing (app_key, status);
create unique index if not exists uq_app_routing_row
  on public.app_approval_routing (app_key, role_type, user_id, level, coalesce(branch_id, -1));

create table if not exists public.cvr_activity_log (
  id bigint generated always as identity primary key,
  record_id bigint,
  app_number text,
  app_key text not null default 'customer_requisition',
  party_name text,
  action text not null,
  from_status text,
  to_status text,
  changed_fields text[],
  remarks text,
  actor_user_id uuid,
  actor_userid text,
  actor_name text,
  created_at timestamptz not null default now()
);
create index if not exists idx_cvr_log_record on public.cvr_activity_log (record_id, created_at desc);

-- Mails waiting to be sent by the cvr-notify Edge Function. The database decides who gets
-- each mail; the browser only passes the mail's id on.
create table if not exists public.cvr_mail_outbox (
  id uuid primary key default gen_random_uuid(),
  record_id bigint,
  to_emails text[] not null default '{}',
  subject text not null,
  body text not null,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  error text
);

alter table public.cvr_applications enable row level security;
alter table public.app_approval_routing enable row level security;
alter table public.cvr_activity_log enable row level security;
alter table public.cvr_mail_outbox enable row level security;
-- No policies on purpose: only the functions below read or write these tables.

-- ── activity log (written only by this trigger) ─────────────────────
create or replace function public.cvr_log_change()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  me record;
  v_fields text[];
  v_action text;
  v_skip text[] := array['updated_at', 'updated_by_user_id'];
begin
  select p.name, p.employee_id into me from public.profiles p where p.id = auth.uid();

  if tg_op = 'INSERT' then
    insert into public.cvr_activity_log (record_id, app_number, party_name, action, to_status, actor_user_id, actor_userid, actor_name)
    values (new.id, new.app_number, new.party_name, 'Created', new.status, auth.uid(), me.employee_id, me.name);
    return new;
  elsif tg_op = 'DELETE' then
    insert into public.cvr_activity_log (record_id, app_number, party_name, action, from_status, actor_user_id, actor_userid, actor_name)
    values (old.id, old.app_number, old.party_name, 'Deleted', old.status, auth.uid(), me.employee_id, me.name);
    return old;
  end if;

  select array_agg(n.key order by n.key) into v_fields
  from jsonb_each(to_jsonb(new)) n
  join jsonb_each(to_jsonb(old)) o on o.key = n.key
  where n.value is distinct from o.value and not (n.key = any (v_skip));
  if v_fields is null then return new; end if;

  v_action := case
    when new.status is distinct from old.status and new.status = 'Submitted' then 'Submitted'
    when new.status is distinct from old.status and new.status = 'Complete' then 'Completed'
    when new.status is distinct from old.status and new.status = 'Draft' and old.status <> 'Draft' then 'Disapproved'
    when new.status is distinct from old.status and new.status like '%Approved' then 'Approved'
    when new.status is distinct from old.status then 'Status changed'
    else 'Edited'
  end;
  insert into public.cvr_activity_log (record_id, app_number, party_name, action, from_status, to_status, changed_fields, remarks, actor_user_id, actor_userid, actor_name)
  values (new.id, new.app_number, new.party_name, v_action,
          case when new.status is distinct from old.status then old.status end,
          case when new.status is distinct from old.status then new.status end,
          v_fields,
          case when new.accounts_remarks is distinct from old.accounts_remarks then new.accounts_remarks end,
          auth.uid(), me.employee_id, me.name);
  return new;
end;
$$;

drop trigger if exists cvr_activity on public.cvr_applications;
create trigger cvr_activity
  after insert or update or delete on public.cvr_applications
  for each row execute function public.cvr_log_change();

-- ── helpers ─────────────────────────────────────────────────────────
create or replace function public.cvr_is_superadmin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE')
$$;

-- The active Customer routing rows of active people (rows with a branch are not used).
create or replace function public.cvr_routing()
returns table (user_id uuid, role_type text, level integer)
language sql stable security definer set search_path = public
as $$
  select r.user_id, r.role_type, r.level
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id and p.status = 'ACTIVE'
  where r.app_key = 'customer_requisition' and r.status = 'Active' and r.branch_id is null
$$;

create or replace function public.cvr_is_approver(p_uid uuid default auth.uid())
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.cvr_routing() r where r.user_id = p_uid)
$$;

-- May this person use the module at all? Super Admin, anyone given the feature, and approvers.
create or replace function public.cvr_can_use()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.cvr_is_superadmin()
      or public.cvr_is_approver()
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE' and p.permissions ? 'customerRequisition')
$$;

-- Accounts layers, lowest first. Only level-0 rows means one step: {0}. Empty = nobody set up.
create or replace function public.cvr_accounts_layers()
returns integer[]
language sql stable security definer set search_path = public
as $$
  select case
    when exists (select 1 from public.cvr_routing() r where r.role_type = 'Accounts' and r.level >= 1)
      then (select array_agg(distinct r.level order by r.level) from public.cvr_routing() r where r.role_type = 'Accounts' and r.level >= 1)
    when exists (select 1 from public.cvr_routing() r where r.role_type = 'Accounts' and r.level = 0)
      then array[0]
    else '{}'::integer[]
  end
$$;

-- The people who may act at a step. For Accounts pass the layer (null = every Accounts row).
create or replace function public.cvr_step_users(p_type text, p_layer integer default null)
returns setof uuid
language sql stable security definer set search_path = public
as $$
  select distinct r.user_id from public.cvr_routing() r
  where case p_type
    when 'C-ACC-L1' then r.role_type = 'Accounts' and (p_layer is null or r.level in (0, p_layer))
    when 'C-MIS-L1' then r.role_type = 'MIS' and r.level in (0, 1)
    when 'C-VP' then r.role_type = 'VP'
    when 'C-MIS-L2' then r.role_type = 'MIS' and r.level in (0, 2)
    when 'C-MIS-L3' then r.role_type = 'MIS' and r.level in (0, 3)
    when 'C-EDP-L1' then r.role_type = 'EDP'
    else false
  end
$$;

-- The step a record waits at, from its status: (type, layer). No row = nothing to approve.
create or replace function public.cvr_step(p_status text, p_current_level integer)
returns table (step_type text, layer integer)
language plpgsql stable security definer set search_path = public
as $$
declare
  v_layers integer[];
begin
  if p_status = 'Submitted' or p_status ~ '^Accounts L[0-9]+ Approved$' then
    v_layers := public.cvr_accounts_layers();
    if cardinality(v_layers) = 0 then return; end if;
    step_type := 'C-ACC-L1';
    layer := case when p_current_level is not null and p_current_level = any (v_layers) then p_current_level else v_layers[1] end;
    return next;
    return;
  end if;
  step_type := case p_status
    when 'ACC-L1 Approved' then 'C-MIS-L1'
    when 'MIS-L1 Approved' then 'C-VP'
    when 'VP Approved' then 'C-MIS-L2'
    when 'MIS-L2 Approved' then 'C-MIS-L3'
    when 'MIS-L3 Approved' then 'C-EDP-L1'
  end;
  if step_type is not null then
    layer := null;
    return next;
  end if;
end;
$$;

-- What a person may do with a record now: only people routed to its CURRENT step act.
create or replace function public.cvr_actions(p_status text, p_current_level integer, p_uid uuid default auth.uid())
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  s record;
  v_type text;
  v_approve boolean := false;
  v_disapprove boolean := false;
  v_complete boolean := false;
begin
  select * into s from public.cvr_step(p_status, p_current_level);
  if s.step_type is not null and p_uid in (select public.cvr_step_users(s.step_type, s.layer)) then
    v_type := s.step_type;
    v_disapprove := true;
    if s.step_type = 'C-EDP-L1' then v_complete := true; else v_approve := true; end if;
  end if;
  -- EDP may complete early, after VP / MIS-L2 / MIS-L3.
  if p_status in ('VP Approved', 'MIS-L2 Approved', 'MIS-L3 Approved') and p_uid in (select public.cvr_step_users('C-EDP-L1')) then
    v_complete := true;
    v_disapprove := true;
    v_type := coalesce(v_type, 'C-EDP-L1');
  end if;
  return jsonb_build_object('approve', v_approve, 'disapprove', v_disapprove, 'complete', v_complete, 'type', v_type);
end;
$$;

-- The highest step this person has a routing row for (null = not an approver).
create or replace function public.cvr_approval_type(p_uid uuid default auth.uid())
returns text
language sql stable security definer set search_path = public
as $$
  select t.step_type from (values
    (1, 'C-ACC-L1', 'Accounts', null::integer),
    (2, 'C-MIS-L1', 'MIS', 1),
    (3, 'C-VP', 'VP', null),
    (4, 'C-MIS-L2', 'MIS', 2),
    (5, 'C-MIS-L3', 'MIS', 3),
    (6, 'C-EDP-L1', 'EDP', null)
  ) as t (ord, step_type, role, lvl)
  where exists (
    select 1 from public.cvr_routing() r
    where r.user_id = p_uid and r.role_type = t.role and (t.lvl is null or r.level in (0, t.lvl))
  )
  order by t.ord desc
  limit 1
$$;

-- Active emails of a set of people.
create or replace function public.cvr_emails(p_ids uuid[])
returns text[]
language sql stable security definer set search_path = public
as $$
  select coalesce(array_agg(distinct lower(btrim(p.email))), '{}')
  from public.profiles p
  where p.id = any (p_ids) and p.status = 'ACTIVE' and nullif(btrim(p.email), '') is not null
    and p.email !~* '\.duroply\.local$'
$$;

-- The requester's reporting manager (profiles.reporting_manager holds an employee code).
create or replace function public.cvr_manager_of(p_uid uuid)
returns uuid
language sql stable security definer set search_path = public
as $$
  select m.id from public.profiles me
  join public.profiles m on upper(btrim(m.employee_id)) = upper(btrim(me.reporting_manager)) and m.status = 'ACTIVE'
  where me.id = p_uid and nullif(btrim(me.reporting_manager), '') is not null
  order by m.created_at
  limit 1
$$;

-- Queues one mail and returns its id (null when nobody has an address).
create or replace function public.cvr_queue_mail(p_record bigint, p_ids uuid[], p_subject text, p_body text)
returns uuid
language plpgsql security definer set search_path = public
as $$
declare
  v_to text[] := public.cvr_emails(p_ids);
  v_id uuid;
begin
  if cardinality(v_to) = 0 then return null; end if;
  insert into public.cvr_mail_outbox (record_id, to_emails, subject, body, created_by)
  values (p_record, v_to, p_subject, p_body, auth.uid())
  returning id into v_id;
  return v_id;
end;
$$;

-- CVR-YYMM-0001: the next running number of this month.
create or replace function public.cvr_next_app_number()
returns text
language plpgsql security definer set search_path = public
as $$
declare
  v_prefix text := 'CVR-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMM') || '-';
  v_last integer;
begin
  perform pg_advisory_xact_lock(hashtext('cvr_app_number'));
  select max(nullif(regexp_replace(a.app_number, '^.*-', ''), '')::integer) into v_last
  from public.cvr_applications a where a.app_number like v_prefix || '%';
  return v_prefix || lpad((coalesce(v_last, 0) + 1)::text, 4, '0');
end;
$$;

-- ── what the signed-in person may do ────────────────────────────────
create or replace function public.cvr_access()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  me record;
begin
  select p.id, p.name, p.employee_id, p.designation, p.email into me from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE';
  if not found then raise exception 'Your account is not active.'; end if;
  return jsonb_build_object(
    'canUse', public.cvr_can_use(),
    'isSuperAdmin', public.cvr_is_superadmin(),
    'approvalType', public.cvr_approval_type(),
    'me', jsonb_build_object('id', me.id, 'name', me.name, 'employeeId', me.employee_id, 'designation', me.designation, 'email', me.email),
    'missingApprovers', (
      select coalesce(jsonb_agg(m), '[]'::jsonb) from (
        select 'Accounts' as m where cardinality(public.cvr_accounts_layers()) = 0
        union all select 'MIS level 1' where not exists (select public.cvr_step_users('C-MIS-L1'))
        union all select 'VP' where not exists (select public.cvr_step_users('C-VP'))
        union all select 'EDP' where not exists (select public.cvr_step_users('C-EDP-L1'))
      ) x
    )
  );
end;
$$;

-- Active portal employees for the Sales Person and Office Use pickers.
create or replace function public.cvr_people()
returns table (id uuid, name text, employee_id text, designation text)
language sql stable security definer set search_path = public
as $$
  select p.id, p.name, p.employee_id, p.designation
  from public.profiles p
  where public.cvr_can_use() and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')
  order by p.name
$$;

-- ── list and read ───────────────────────────────────────────────────
-- Super Admin and approvers see every Customer record; everyone else sees their own.
create or replace function public.cvr_list()
returns table (id bigint, app_number text, party_name text, party_type text, category text, zone text,
               created_at timestamptz, status text, submitted_by_user_id uuid)
language sql stable security definer set search_path = public
as $$
  select a.id, a.app_number, a.party_name, a.party_type, a.category, a.zone, a.created_at, a.status, a.submitted_by_user_id
  from public.cvr_applications a
  where public.cvr_can_use()
    and a.party_type = 'Customer'
    and (public.cvr_is_superadmin() or public.cvr_is_approver() or a.submitted_by_user_id = auth.uid())
  order by a.created_at desc
$$;

-- One record with what the caller may do with it. Null when the caller may not see it.
create or replace function public.cvr_get(p_id bigint)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  a public.cvr_applications;
  v_owner boolean;
begin
  select * into a from public.cvr_applications where id = p_id;
  if not found or not public.cvr_can_use() then return null; end if;
  v_owner := a.submitted_by_user_id = auth.uid();
  if not (public.cvr_is_superadmin() or public.cvr_is_approver() or v_owner) then return null; end if;
  return to_jsonb(a) || jsonb_build_object(
    'submitted_by_name', (select p.name from public.profiles p where p.id = a.submitted_by_user_id),
    'submitted_by_employee_id', (select p.employee_id from public.profiles p where p.id = a.submitted_by_user_id),
    'actions', public.cvr_actions(a.status, a.current_level),
    'can_edit', public.cvr_is_superadmin() or public.cvr_is_approver() or v_owner,
    'can_delete', a.status in ('Draft', 'New', 'Disapproved') and (public.cvr_is_superadmin() or v_owner)
  );
end;
$$;

-- ── save (draft or submit) ──────────────────────────────────────────
-- p holds the form columns. p_status is 'Draft' or 'Submitted'. Returns { id, appNumber, mailId }.
create or replace function public.cvr_save(p_id bigint, p jsonb, p_status text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v public.cvr_applications;
  cur public.cvr_applications;
  v_id bigint := p_id;
  v_no text;
  v_layers integer[];
  v_missing text[] := '{}';
  v_mail uuid;
  v_erp_ok boolean := public.cvr_is_superadmin() or public.cvr_approval_type() = 'C-EDP-L1';
  v_req text;
begin
  if not public.cvr_can_use() then raise exception 'You have not been given access to Customer Requisition.'; end if;
  if p_status not in ('Draft', 'Submitted') then raise exception 'Unknown status.'; end if;
  v := jsonb_populate_record(null::public.cvr_applications, p);
  v.party_type := coalesce(nullif(btrim(v.party_type), ''), 'Customer');
  if v.erp_code is not null then v.erp_code := upper(btrim(v.erp_code)); end if;
  if nullif(v.erp_code, '') is null then v.erp_code := null; end if;

  if p_id is not null then
    select * into cur from public.cvr_applications where id = p_id for update;
    if not found then raise exception 'Record not found.'; end if;
    if not (public.cvr_is_superadmin() or public.cvr_is_approver() or cur.submitted_by_user_id = auth.uid()) then
      raise exception 'You do not have permission to edit this application.';
    end if;
    -- Only EDP or the Super Admin may change the ERP Code.
    if not v_erp_ok then v.erp_code := cur.erp_code; end if;
  elsif not v_erp_ok then
    v.erp_code := null;
  end if;

  if p_status = 'Submitted' then
    -- The HTML's submit checks.
    foreach v_req in array array['category', 'party_name', 'constitution', 'email', 'gst_type', 'gst_status', 'pan', 'gst_state'] loop
      if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'Please fill in all required fields (%).', v_req; end if;
    end loop;
    if v.party_type = 'Customer' then
      foreach v_req in array array['billing_addr1', 'billing_city', 'billing_pin', 'billing_state', 'contact_person', 'mobile', 'sales_person_id', 'zone', 'market_name', 'cluster_name'] loop
        if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'Please fill in all required fields (%).', v_req; end if;
      end loop;
      if jsonb_array_length(coalesce(v.proprietors, '[]'::jsonb)) = 0 then raise exception 'At least one Proprietor/Partner row required'; end if;
    end if;
    if v.pan !~ '^[A-Z]{5}[0-9]{4}[A-Z]$' then raise exception 'Invalid PAN format (AAAAA9999A)'; end if;
    if v.gst_status = 'Registered' and coalesce(v.gst_no, '') !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9]Z[A-Z0-9]$' then
      raise exception 'Invalid GST number format';
    end if;
    -- An approver is needed at every step that cannot be skipped (MIS 2 and 3 are optional).
    v_layers := public.cvr_accounts_layers();
    if cardinality(v_layers) = 0 then v_missing := v_missing || 'Accounts'; end if;
    if not exists (select public.cvr_step_users('C-MIS-L1')) then v_missing := v_missing || 'MIS level 1'; end if;
    if not exists (select public.cvr_step_users('C-VP')) then v_missing := v_missing || 'VP'; end if;
    if not exists (select public.cvr_step_users('C-EDP-L1')) then v_missing := v_missing || 'EDP'; end if;
    if cardinality(v_missing) > 0 then
      raise exception 'No approver is set up for: %. Ask the Super Admin to add them under Approvers.', array_to_string(v_missing, ', ');
    end if;
  end if;

  if p_id is null then
    v_no := public.cvr_next_app_number();
    insert into public.cvr_applications (app_number, submitted_by_user_id) values (v_no, auth.uid()) returning id into v_id;
  end if;

  update public.cvr_applications a set
    status = p_status,
    updated_by_user_id = auth.uid(),
    submitted_at = case when p_status = 'Submitted' then now() else a.submitted_at end,
    current_level = case when p_status = 'Submitted' then v_layers[1] else a.current_level end,
    party_type = v.party_type, enterprise_type = v.enterprise_type, category = v.category, party_name = v.party_name,
    constitution = v.constitution, constitution_other = v.constitution_other, selling_branch_id = v.selling_branch_id,
    dealership_area = v.dealership_area, dealership_state = v.dealership_state,
    zone = v.zone, market_name = v.market_name, cluster_name = v.cluster_name, type_of_city = v.type_of_city,
    billing_addr1 = v.billing_addr1, billing_addr2 = v.billing_addr2, billing_addr3 = v.billing_addr3,
    billing_city = v.billing_city, billing_state = v.billing_state, billing_pin = v.billing_pin,
    contact_person = v.contact_person, email = v.email, mobile = v.mobile, alt_mobile = v.alt_mobile, whatsapp = v.whatsapp,
    gst_type = v.gst_type, gst_status = v.gst_status, gst_no = v.gst_no, gst_state = v.gst_state, pan = v.pan,
    dealer_code = v.dealer_code, payment_terms_type = v.payment_terms_type, erp_code = v.erp_code,
    credit_limit = coalesce(v.credit_limit, 0), credit_days = coalesce(v.credit_days, 0), sales_person_id = v.sales_person_id,
    biz_nature = v.biz_nature, biz_date = v.biz_date, biz_year = v.biz_year, godown_area = v.godown_area,
    shop_type = v.shop_type, godown_type = v.godown_type, residence_type = v.residence_type,
    expected_business = v.expected_business, payment_terms = v.payment_terms,
    capacity_invest = v.capacity_invest, total_invest = v.total_invest, convicted = v.convicted, remarks = v.remarks,
    exp_brand_duro = coalesce(v.exp_brand_duro, false), exp_brand_tower = coalesce(v.exp_brand_tower, false),
    exp_brand_ntd = coalesce(v.exp_brand_ntd, false), exp_brand_other = coalesce(v.exp_brand_other, false),
    exp_brand_other_name = v.exp_brand_other_name,
    proprietors = coalesce(v.proprietors, '[]'), signatories = coalesce(v.signatories, '[]'),
    shipping_addresses = coalesce(v.shipping_addresses, '[]'), bank_details = coalesce(v.bank_details, '[]'),
    other_brands = coalesce(v.other_brands, '[]'), stockists = coalesce(v.stockists, '[]'),
    cheques = coalesce(v.cheques, '[]'), ref_details = coalesce(v.ref_details, '[]'),
    pan_image_b64 = v.pan_image_b64, pan_image_name = v.pan_image_name,
    gst_image_b64 = v.gst_image_b64, gst_image_name = v.gst_image_name
  where a.id = v_id
  returning * into cur;

  -- Submitted: mail the requester's manager and the first Accounts layer.
  if p_status = 'Submitted' then
    v_mail := public.cvr_queue_mail(
      v_id,
      array(select public.cvr_step_users('C-ACC-L1', cur.current_level)) || public.cvr_manager_of(cur.submitted_by_user_id),
      format('[Action Required] Customer/Vendor Requisition %s submitted', cur.app_number),
      format(E'Dear Approver,\n\nA new Customer/Vendor Requisition %s has been submitted by %s and is pending your review.\n\nParty Name: %s\nParty Type: %s\n\nPlease login to the portal to review.\n\n— Duroply Portal',
             cur.app_number, coalesce((select p.name from public.profiles p where p.id = auth.uid()), ''), coalesce(cur.party_name, '—'), coalesce(cur.party_type, '—'))
    );
  end if;
  return jsonb_build_object('id', v_id, 'appNumber', cur.app_number, 'mailId', v_mail);
end;
$$;

-- ── approve / disapprove / complete ─────────────────────────────────
-- p_action: 'approve', 'disapprove' or 'complete' (EDP, with the ERP Code). Returns { status, mailId }.
create or replace function public.cvr_decide(p_id bigint, p_action text, p_remark text default null, p_erp_code text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  a public.cvr_applications;
  acts jsonb;
  v_type text;
  v_status text;
  v_layers integer[];
  v_done integer;
  v_next integer;
  v_erp text := upper(btrim(coalesce(p_erp_code, '')));
  v_remark text := nullif(btrim(coalesce(p_remark, '')), '');
  v_mail uuid;
  v_ids uuid[];
  s record;
begin
  select * into a from public.cvr_applications where id = p_id for update;
  if not found then raise exception 'Record not found'; end if;
  acts := public.cvr_actions(a.status, a.current_level);
  if not coalesce((acts->>p_action)::boolean, false) then
    raise exception 'You cannot do this for this request at its current stage.';
  end if;
  v_type := acts->>'type';

  if p_action = 'disapprove' then
    update public.cvr_applications set status = 'Draft', accounts_remarks = coalesce(v_remark, accounts_remarks), updated_by_user_id = auth.uid()
    where id = p_id;
    v_ids := array(
      select public.cvr_step_users(t) from unnest(case v_type
        when 'C-MIS-L1' then array['C-ACC-L1']
        when 'C-VP' then array['C-ACC-L1', 'C-MIS-L1']
        when 'C-MIS-L2' then array['C-ACC-L1', 'C-MIS-L1', 'C-VP']
        when 'C-MIS-L3' then array['C-ACC-L1', 'C-MIS-L1', 'C-VP', 'C-MIS-L2']
        when 'C-EDP-L1' then array['C-ACC-L1', 'C-MIS-L1', 'C-VP', 'C-MIS-L2', 'C-MIS-L3']
        else array[]::text[] end) t
    ) || a.submitted_by_user_id;
    v_mail := public.cvr_queue_mail(p_id, v_ids,
      format('[Returned] CVR %s disapproved by %s', a.app_number, v_type),
      format(E'Dear All,\n\nRequisition %s (%s) has been disapproved by %s%s.\n\nThe request has been returned to Draft for revision.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_type, coalesce(' with remark: ' || v_remark, '')));
    return jsonb_build_object('status', 'Draft', 'mailId', v_mail);
  end if;

  if p_action = 'complete' then
    if v_erp = '' then raise exception 'Please enter ERP Code before marking Complete'; end if;
    if v_erp !~ '^[A-Z0-9]{1,10}$' then raise exception 'ERP Code must be max 10 alphanumeric characters'; end if;
    update public.cvr_applications set status = 'Complete', erp_code = v_erp, edp_completed_by = auth.uid(), edp_completed_at = now(),
      updated_by_user_id = auth.uid()
    where id = p_id;
    v_ids := array(select r.user_id from public.cvr_routing() r) || a.submitted_by_user_id || public.cvr_manager_of(a.submitted_by_user_id);
    v_mail := public.cvr_queue_mail(p_id, v_ids,
      format('CVR %s is now Complete', a.app_number),
      format(E'Dear All,\n\nRequisition %s (%s) has been marked as Complete by EDP.\n\n— Duroply Portal', a.app_number, coalesce(a.party_name, '—')));
    return jsonb_build_object('status', 'Complete', 'mailId', v_mail);
  end if;

  -- approve
  v_status := case v_type
    when 'C-ACC-L1' then 'ACC-L1 Approved'
    when 'C-MIS-L1' then 'MIS-L1 Approved'
    when 'C-VP' then 'VP Approved'
    when 'C-MIS-L2' then 'MIS-L2 Approved'
    when 'C-MIS-L3' then 'MIS-L3 Approved'
  end;
  if v_status is null then raise exception 'Unknown approval type'; end if;

  if v_type = 'C-ACC-L1' then
    -- Accounts may have several layers: a layer that is not the last passes the record to the next one.
    v_layers := public.cvr_accounts_layers();
    select * into s from public.cvr_step(a.status, a.current_level);
    v_done := coalesce(s.layer, v_layers[1]);
    select min(l) into v_next from unnest(v_layers) l where l > v_done;
    if v_next is not null then
      update public.cvr_applications set status = 'Accounts L' || v_done || ' Approved', current_level = v_next, updated_by_user_id = auth.uid()
      where id = p_id;
      v_mail := public.cvr_queue_mail(p_id, array(select public.cvr_step_users('C-ACC-L1', v_next)),
        format('[Action Required] CVR %s approved at Accounts level %s', a.app_number, v_done),
        format(E'Dear Approver,\n\nRequisition %s (%s) has been approved at Accounts level %s and is now pending your review at level %s.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
               a.app_number, coalesce(a.party_name, '—'), v_done, v_next));
      return jsonb_build_object('status', 'Accounts L' || v_done || ' Approved', 'mailId', v_mail);
    end if;
    update public.cvr_applications set status = v_status, accounts_approved_by = auth.uid(), accounts_approved_at = now(), updated_by_user_id = auth.uid()
    where id = p_id;
  else
    update public.cvr_applications set status = v_status, updated_by_user_id = auth.uid() where id = p_id;
  end if;

  v_ids := array(
    select public.cvr_step_users(t) from unnest(case v_type
      when 'C-ACC-L1' then array['C-MIS-L1']
      when 'C-MIS-L1' then array['C-VP']
      when 'C-VP' then array['C-MIS-L2', 'C-EDP-L1']
      when 'C-MIS-L2' then array['C-MIS-L3', 'C-EDP-L1']
      when 'C-MIS-L3' then array['C-EDP-L1']
      else array[]::text[] end) t
  );
  v_mail := public.cvr_queue_mail(p_id, v_ids,
    format('[Action Required] CVR %s approved by %s', a.app_number, v_type),
    format(E'Dear Approver,\n\nRequisition %s (%s) has been approved by %s and is now pending your review.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
           a.app_number, coalesce(a.party_name, '—'), v_type));
  return jsonb_build_object('status', v_status, 'mailId', v_mail);
end;
$$;

-- ── delete, office use, history ─────────────────────────────────────
create or replace function public.cvr_delete(p_id bigint)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  a public.cvr_applications;
begin
  select * into a from public.cvr_applications where id = p_id for update;
  if not found then raise exception 'Record not found.'; end if;
  if a.status not in ('Draft', 'New', 'Disapproved') then raise exception 'Only a Draft or Disapproved application can be deleted.'; end if;
  if not (public.cvr_is_superadmin() or a.submitted_by_user_id = auth.uid()) then raise exception 'You can delete only your own application.'; end if;
  delete from public.cvr_applications where id = p_id;
end;
$$;

-- For Office Use: the Super Admin only.
create or replace function public.cvr_save_office_use(p_id bigint, p jsonb)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Access denied'; end if;
  update public.cvr_applications set office_use = p, updated_by_user_id = auth.uid() where id = p_id;
  if not found then raise exception 'Record not found.'; end if;
end;
$$;

create or replace function public.cvr_history(p_id bigint)
returns setof public.cvr_activity_log
language sql stable security definer set search_path = public
as $$
  select l.* from public.cvr_activity_log l
  where public.cvr_is_superadmin() and l.record_id = p_id
  order by l.created_at desc
  limit 200
$$;

-- ── approvers (app_approval_routing), Super Admin only ──────────────
create or replace function public.cvr_routing_list()
returns table (id bigint, role_type text, level integer, status text, user_id uuid, name text, employee_id text, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
  select r.id, r.role_type, r.level, r.status, r.user_id, p.name, p.employee_id, r.created_at
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id
  where public.cvr_is_superadmin() and r.app_key = 'customer_requisition' and r.branch_id is null
  order by case r.role_type when 'Accounts' then 1 when 'MIS' then 2 when 'VP' then 3 when 'EDP' then 4 else 5 end, r.level, p.name
$$;

create or replace function public.cvr_routing_add(p_user uuid, p_role text, p_level integer)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change approvers.'; end if;
  if p_role not in ('Accounts', 'MIS', 'VP', 'EDP') then raise exception 'Unknown department.'; end if;
  if p_level is null or p_level < 0 or (p_role = 'MIS' and p_level > 3) then raise exception 'Invalid level.'; end if;
  if not exists (select 1 from public.profiles p where p.id = p_user and p.status = 'ACTIVE') then raise exception 'Pick an active employee.'; end if;
  insert into public.app_approval_routing (app_key, role_type, user_id, level, status)
  values ('customer_requisition', p_role, p_user, p_level, 'Active')
  on conflict (app_key, role_type, user_id, level, coalesce(branch_id, -1)) do update set status = 'Active';
end;
$$;

create or replace function public.cvr_routing_set_status(p_id bigint, p_status text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change approvers.'; end if;
  if p_status not in ('Active', 'Inactive') then raise exception 'Unknown status.'; end if;
  update public.app_approval_routing set status = p_status where id = p_id and app_key = 'customer_requisition';
end;
$$;

create or replace function public.cvr_routing_remove(p_id bigint)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change approvers.'; end if;
  delete from public.app_approval_routing where id = p_id and app_key = 'customer_requisition';
end;
$$;

-- ── grants ──────────────────────────────────────────────────────────
do $$
declare
  f text;
begin
  foreach f in array array[
    'cvr_is_superadmin()', 'cvr_routing()', 'cvr_is_approver(uuid)', 'cvr_can_use()', 'cvr_accounts_layers()',
    'cvr_step_users(text, integer)', 'cvr_step(text, integer)', 'cvr_actions(text, integer, uuid)', 'cvr_approval_type(uuid)',
    'cvr_emails(uuid[])', 'cvr_manager_of(uuid)', 'cvr_queue_mail(bigint, uuid[], text, text)', 'cvr_next_app_number()',
    'cvr_access()', 'cvr_people()', 'cvr_list()', 'cvr_get(bigint)', 'cvr_save(bigint, jsonb, text)',
    'cvr_decide(bigint, text, text, text)', 'cvr_delete(bigint)', 'cvr_save_office_use(bigint, jsonb)', 'cvr_history(bigint)',
    'cvr_routing_list()', 'cvr_routing_add(uuid, text, integer)', 'cvr_routing_set_status(bigint, text)', 'cvr_routing_remove(bigint)',
    'cvr_log_change()'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
  end loop;
  -- Internal helpers stay closed; the screen calls only these.
  foreach f in array array[
    'cvr_access()', 'cvr_people()', 'cvr_list()', 'cvr_get(bigint)', 'cvr_save(bigint, jsonb, text)',
    'cvr_decide(bigint, text, text, text)', 'cvr_delete(bigint)', 'cvr_save_office_use(bigint, jsonb)', 'cvr_history(bigint)',
    'cvr_routing_list()', 'cvr_routing_add(uuid, text, integer)', 'cvr_routing_set_status(bigint, text)', 'cvr_routing_remove(bigint)'
  ] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end;
$$;
