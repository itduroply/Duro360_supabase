-- Expense module (Employee Portal), BRD/FRD v1.2.
-- Replaces the browser-only store in src/api/expenseApi.js.
--
-- What this creates
--   expense_role_member   who holds each approval role (HR, HR Head, Finance Controller, AGM, MD ...)
--   expense_claim         one claim (outstation / local / other), with status, result, stage and payment
--   expense_claim_line    expense lines of a claim (for the register by account head)
--   expense_advance       advance requests and the ledger figures (issued, adjusted)
--   expense_travel        travel requests (prior approval)
--   expense_step          the approval route of a claim, advance or travel request, one row per step
--   expense_notification  in-app notices
--   expense_audit         audit trail, never deleted (BRD 8.8, R-56)
--
-- Rules enforced here, in the database (BRD 7.1): R-37 nobody approves their own item, R-40 comment to
-- return or reject, R-41 return goes back to the same reviewer unless the amount went up or the result
-- changed, R-42 HR and Finance tick every line and five points, R-45 MD steps in when the claimant holds
-- the role, R-46 a claim with a variance is approved by the HR Head at the HR step, R-47/R-48 only the
-- Finance Controller pays a Passed claim, advance netting, R-04 late flag worked out on the server.
--
-- Known limit: the policy result (Within policy / Variance / Exception) and the total are worked out by
-- the app (src/utils/expensePolicy.js) and sent in. The server blocks a Blocked result but does not yet
-- recalculate limits. FRD 8.2 asks for a server check; that is the next step.
--
-- Run this whole file in the Supabase SQL editor. Nothing here deletes or changes existing tables.

-- ---------------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------------
create table if not exists public.expense_role_member (
  role text not null check (role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM','MD','MD_DELEGATE','GM','VP_SALES','HOD','EXPENSE_ADMIN')),
  employee_code text not null,
  note text,
  created_at timestamptz not null default now(),
  primary key (role, employee_code)
);

create table if not exists public.expense_counter (
  key text primary key,
  last_value integer not null default 0
);

create table if not exists public.expense_claim (
  id uuid primary key default gen_random_uuid(),
  number text unique,
  user_id uuid not null,
  employee_code text not null,
  employee_name text,
  card text not null check (card in ('outstation','local','other')),
  status text not null default 'Draft' check (status in ('Draft','Pending','Returned','Rejected','Passed','Paid')),
  result text check (result in ('Within policy','Variance','Exception')),
  grade text,
  purpose text,
  from_city text,
  to_city text,
  depart_date date,
  return_date date,
  claim_date date,
  total numeric(12,2) not null default 0,
  ticket_paid numeric(12,2) not null default 0,
  hotel_paid numeric(12,2) not null default 0,
  advance_applied numeric(12,2) not null default 0,
  net_payable numeric(12,2),
  payment_ref text,
  paid_at timestamptz,
  late boolean not null default false,
  stage integer not null default 0,
  cycle integer not null default 1,
  returned_total numeric(12,2),
  returned_result text,
  returned_stage integer,
  policy_version integer not null default 1,
  payload jsonb not null default '{}'::jsonb,
  submitted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists expense_claim_user_idx on public.expense_claim (user_id, created_at desc);
create index if not exists expense_claim_status_idx on public.expense_claim (status, stage);

create table if not exists public.expense_claim_line (
  claim_id uuid not null references public.expense_claim(id) on delete cascade,
  seq integer not null,
  expense_type text not null,
  account_head text,
  line_date date,
  amount numeric(12,2) not null default 0,
  gst numeric(12,2) not null default 0,
  bill_name text,
  particulars text,
  primary key (claim_id, seq)
);

create table if not exists public.expense_advance (
  id uuid primary key default gen_random_uuid(),
  number text unique not null,
  user_id uuid not null,
  employee_code text not null,
  employee_name text,
  amount numeric(12,2) not null check (amount > 0),
  purpose text not null,
  status text not null default 'Requested' check (status in ('Requested','Approved','Returned','Rejected','Issued')),
  stage integer not null default 0,
  returned_stage integer,
  issued numeric(12,2) not null default 0,
  adjusted numeric(12,2) not null default 0,
  requested_at timestamptz not null default now(),
  issued_at timestamptz
);
create index if not exists expense_advance_user_idx on public.expense_advance (user_id, requested_at desc);

create table if not exists public.expense_travel (
  id uuid primary key default gen_random_uuid(),
  number text unique not null,
  user_id uuid not null,
  employee_code text not null,
  employee_name text,
  from_city text not null,
  to_city text not null,
  start_date date not null,
  end_date date not null,
  purpose text not null,
  mode text,
  needs jsonb not null default '{}'::jsonb,
  status text not null default 'Pending' check (status in ('Pending','Approved','Rejected')),
  stage integer not null default 0,
  decision_note text,
  created_at timestamptz not null default now()
);
create index if not exists expense_travel_user_idx on public.expense_travel (user_id, created_at desc);

create table if not exists public.expense_step (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('claim','advance','travel')),
  ref_id uuid not null,
  seq integer not null,
  label text not null,
  step_role text not null,          -- RM and VARIANCE are named people; the rest are roles
  approver_code text,               -- set for named steps
  state text not null default 'pending' check (state in ('pending','approved','returned','rejected')),
  acted_by_code text,
  acted_by_name text,
  acted_at timestamptz,
  comment text,
  checks jsonb,
  unique (kind, ref_id, seq)
);
create index if not exists expense_step_ref_idx on public.expense_step (kind, ref_id);

create table if not exists public.expense_notification (
  id uuid primary key default gen_random_uuid(),
  employee_code text not null,
  message text not null,
  ref_kind text,
  ref_id uuid,
  read boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists expense_notification_code_idx on public.expense_notification (employee_code, created_at desc);

create table if not exists public.expense_audit (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor_code text,
  actor_name text,
  action text not null,
  ref_kind text,
  ref_id uuid,
  ref_number text,
  detail text
);
create index if not exists expense_audit_ref_idx on public.expense_audit (ref_kind, ref_id, at);

-- Default people from BRD section 4 and open items 16 to 18. Confirm them; change here or with SQL.
-- S10098 (Finance Controller) is not in the HR file (BRD open item 18). Until that person has a login,
-- claims wait at the Finance step.
insert into public.expense_role_member (role, employee_code, note) values
  ('HR',      'D10586', 'Mohit Bhalla, HR Head'),
  ('HR_HEAD', 'D10586', 'Mohit Bhalla, HR Head'),
  ('FINANCE', 'S10098', 'Finance Controller (not in HR file, BRD open item 18)'),
  ('AGM',     'S10018', 'Vimal Malpani, AGM Accounts'),
  ('MD',      'S01512', 'Akhilesh Chitlangia, MD and CEO')
on conflict do nothing;

-- ---------------------------------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_my_code() returns text
language sql stable security definer set search_path = public as $$
  select upper(btrim(employee_id)) from public.profiles where id = auth.uid()
$$;

create or replace function public.expense_has_role(p_role text, p_code text default null) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.expense_role_member m
    where m.employee_code = upper(btrim(coalesce(p_code, public.expense_my_code())))
      and (m.role = p_role or (p_role = 'MD' and m.role = 'MD_DELEGATE'))
  )
$$;

create or replace function public.expense_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'SUPERADMIN' and p.status = 'ACTIVE')
      or public.expense_has_role('EXPENSE_ADMIN')
$$;

-- True when the person holds any finance, HR or MD role (they may read every claim, BRD R-55).
create or replace function public.expense_is_reviewer() returns boolean
language sql stable security definer set search_path = public as $$
  select public.expense_is_admin() or exists (
    select 1 from public.expense_role_member m
    where m.employee_code = public.expense_my_code() and m.role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM','MD','MD_DELEGATE')
  )
$$;

create or replace function public.expense_manager_of(p_code text) returns text
language sql stable security definer set search_path = public as $$
  select upper(nullif(btrim(h.reporting_manager), ''))
  from public.hr_users h where upper(btrim(h.employee_id)) = upper(btrim(p_code)) limit 1
$$;

-- MT, NA and blank grades are held at M0 (BRD 2, grade row).
create or replace function public.expense_grade_of(p_code text) returns text
language sql stable security definer set search_path = public as $$
  select case when upper(btrim(h.grade)) ~ '^M[0-8]$' then upper(btrim(h.grade)) else 'M0' end
  from public.hr_users h where upper(btrim(h.employee_id)) = upper(btrim(p_code)) limit 1
$$;

create or replace function public.expense_rank(p_result text) returns integer
language sql immutable as $$
  select case p_result when 'Exception' then 2 when 'Variance' then 1 else 0 end
$$;

create or replace function public.expense_next(p_key text) returns integer
language plpgsql security definer set search_path = public as $$
declare v integer;
begin
  insert into public.expense_counter (key, last_value) values (p_key, 1)
  on conflict (key) do update set last_value = public.expense_counter.last_value + 1
  returning last_value into v;
  return v;
end $$;

create or replace function public.expense_log(p_action text, p_kind text, p_id uuid, p_number text, p_detail text) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into public.expense_audit (actor_code, actor_name, action, ref_kind, ref_id, ref_number, detail)
  values (public.expense_my_code(), (select name from public.profiles where id = auth.uid()), p_action, p_kind, p_id, p_number, p_detail);
end $$;

create or replace function public.expense_notify(p_code text, p_message text, p_kind text, p_id uuid) returns void
language sql security definer set search_path = public as $$
  insert into public.expense_notification (employee_code, message, ref_kind, ref_id)
  select upper(btrim(p_code)), p_message, p_kind, p_id where p_code is not null
$$;

-- Tell whoever must act on the step now: the named person, or every holder of the role.
create or replace function public.expense_notify_step(p_kind text, p_id uuid, p_seq integer, p_message text) returns void
language plpgsql security definer set search_path = public as $$
declare s public.expense_step;
begin
  select * into s from public.expense_step where kind = p_kind and ref_id = p_id and seq = p_seq;
  if not found then return; end if;
  if s.approver_code is not null then
    perform public.expense_notify(s.approver_code, p_message, p_kind, p_id);
  else
    insert into public.expense_notification (employee_code, message, ref_kind, ref_id)
    select m.employee_code, p_message, p_kind, p_id from public.expense_role_member m
    where m.role = s.step_role or (s.step_role = 'MD' and m.role = 'MD_DELEGATE');
  end if;
end $$;

-- May the signed-in person decide this step?
create or replace function public.expense_can_act(s public.expense_step) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when s.state <> 'pending' then false
    when s.approver_code is not null then s.approver_code = public.expense_my_code()
    else public.expense_has_role(s.step_role)
  end
$$;

-- Can the signed-in person open this claim, advance or travel request? (BRD R-55)
create or replace function public.expense_can_see(p_kind text, p_id uuid, p_owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_owner = auth.uid()
      or public.expense_is_reviewer()
      or exists (select 1 from public.expense_step s where s.kind = p_kind and s.ref_id = p_id and s.approver_code = public.expense_my_code())
$$;

-- ---------------------------------------------------------------------------------------------------
-- Approval route (BRD 6.1, 6.5, R-37 to R-39, R-45, R-46)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_role_or_md(p_role text, p_claimant text) returns text
language sql stable security definer set search_path = public as $$
  -- The claimant holds the role and nobody else does: the MD does the step instead (R-45, R-46).
  select case when exists (select 1 from public.expense_role_member where role = p_role and employee_code = p_claimant)
              and not exists (select 1 from public.expense_role_member where role = p_role and employee_code <> p_claimant)
              then 'MD' else p_role end
$$;

create or replace function public.expense_build_steps(p_kind text, p_id uuid, p_result text, p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_seq integer := 0;
  v_rm text := public.expense_manager_of(p_code);
  v_var text;
  v_grade text := public.expense_grade_of(p_code);
  v_hr text;
  v_fin text;
  v_agm text;
begin
  delete from public.expense_step where kind = p_kind and ref_id = p_id;
  if v_rm = p_code then v_rm := null; end if;

  -- Step 1: the Reporting Manager. Without one in the HR file the MD decides.
  if v_rm is not null then
    insert into public.expense_step (kind, ref_id, seq, label, step_role, approver_code) values (p_kind, p_id, v_seq, 'Reporting Manager', 'RM', v_rm);
  else
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'MD (no Reporting Manager on file)', 'MD');
  end if;
  v_seq := v_seq + 1;

  if p_kind = 'claim' then
    if p_result = 'Variance' then
      if substr(v_grade, 2)::int >= 4 then
        insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'Variance approver (VP Sales)', 'VP_SALES');
        v_seq := v_seq + 1;
      else
        v_var := public.expense_manager_of(v_rm);
        if v_var is not null and v_var <> p_code and v_var <> v_rm then
          insert into public.expense_step (kind, ref_id, seq, label, step_role, approver_code) values (p_kind, p_id, v_seq, 'Variance approver', 'VARIANCE', v_var);
          v_seq := v_seq + 1;
        end if;
      end if;
    elsif p_result = 'Exception' then
      insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'MD / Designated Authority', 'MD');
      v_seq := v_seq + 1;
    end if;

    -- HR review. A variance needs the HR Head (R-46).
    v_hr := public.expense_role_or_md(case when p_result = 'Variance' then 'HR_HEAD' else 'HR' end, p_code);
    insert into public.expense_step (kind, ref_id, seq, label, step_role)
      values (p_kind, p_id, v_seq, case when p_result = 'Variance' then 'HR Head review' else 'HR review' end, v_hr);
    v_seq := v_seq + 1;

    v_fin := public.expense_role_or_md('FINANCE', p_code);
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'Finance Controller (in-depth check)', v_fin);
    v_seq := v_seq + 1;

    if exists (select 1 from public.expense_role_member where role = 'FINANCE_HOD' and employee_code <> p_code) then
      insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'Finance HOD', 'FINANCE_HOD');
      v_seq := v_seq + 1;
    end if;

    v_agm := public.expense_role_or_md('AGM', p_code);
    if v_agm = 'AGM' then
      insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'AGM Accounts', 'AGM');
    end if;  -- the claimant is the only AGM Accounts holder: the step is skipped (R-45)

  elsif p_kind = 'advance' then
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'Finance Controller (in-depth check)', public.expense_role_or_md('FINANCE', p_code));
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq + 1, 'AGM Accounts', 'AGM');
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq + 2, 'Finance Controller (issue)', 'FINANCE');

  elsif p_kind = 'travel' and p_result = 'own' then
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'HOD', 'HOD');
  end if;
end $$;

-- ---------------------------------------------------------------------------------------------------
-- Profile for the Expense screens: grade, base city text, code, roles
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_get_profile() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'employeeCode', public.expense_my_code(),
    'name', p.name,
    'grade', public.expense_grade_of(p.employee_id),
    'rawGrade', p.grade,
    'subBranch', p.hr_sub_branch,
    'branch', p.hr_branch,
    'managerCode', public.expense_manager_of(p.employee_id),
    'managerName', (select h.full_name from public.hr_users h where upper(btrim(h.employee_id)) = public.expense_manager_of(p.employee_id) limit 1),
    'roles', coalesce((select jsonb_agg(m.role) from public.expense_role_member m where m.employee_code = public.expense_my_code()), '[]'::jsonb),
    'isAdmin', public.expense_is_admin(),
    'hasReports', exists (select 1 from public.hr_users h where upper(nullif(btrim(h.reporting_manager), '')) = public.expense_my_code())
  )
  from public.profiles p where p.id = auth.uid()
$$;

-- ---------------------------------------------------------------------------------------------------
-- Claims
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_save_claim(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  v_id uuid := nullif(p->>'id', '')::uuid;
  v_row public.expense_claim;
  v_n integer := 0;
  l jsonb;
begin
  if v_me is null then raise exception 'Your profile has no employee code. Contact the administrator.'; end if;
  if (p->>'card') not in ('outstation','local','other') then raise exception 'Unknown claim card.'; end if;

  if v_id is not null then
    select * into v_row from public.expense_claim where id = v_id for update;
    if not found or v_row.user_id <> auth.uid() then raise exception 'Claim not found.'; end if;
    if v_row.status not in ('Draft','Returned') then raise exception 'Only a draft or a returned claim can be edited.'; end if;
    update public.expense_claim set
      purpose = p->>'purpose', from_city = p->>'fromCity', to_city = p->>'toCity',
      depart_date = nullif(p->>'departDate','')::date, return_date = nullif(p->>'returnDate','')::date, claim_date = nullif(p->>'claimDate','')::date,
      ticket_paid = coalesce(nullif(p->>'ticketPaid','')::numeric, 0), hotel_paid = coalesce(nullif(p->>'hotelPaid','')::numeric, 0),
      total = coalesce(nullif(p->>'total','')::numeric, 0), payload = p - 'id', updated_at = now()
    where id = v_id;
  else
    insert into public.expense_claim (user_id, employee_code, employee_name, card, grade, purpose, from_city, to_city, depart_date, return_date, claim_date, ticket_paid, hotel_paid, total, payload)
    values (auth.uid(), v_me, (select name from public.profiles where id = auth.uid()), p->>'card', public.expense_grade_of(v_me), p->>'purpose', p->>'fromCity', p->>'toCity',
      nullif(p->>'departDate','')::date, nullif(p->>'returnDate','')::date, nullif(p->>'claimDate','')::date,
      coalesce(nullif(p->>'ticketPaid','')::numeric, 0), coalesce(nullif(p->>'hotelPaid','')::numeric, 0), coalesce(nullif(p->>'total','')::numeric, 0), p - 'id')
    returning id into v_id;
  end if;

  delete from public.expense_claim_line where claim_id = v_id;
  for l in select * from jsonb_array_elements(coalesce(p->'lines', '[]'::jsonb)) loop
    v_n := v_n + 1;
    insert into public.expense_claim_line (claim_id, seq, expense_type, account_head, line_date, amount, gst, bill_name, particulars)
    values (v_id, v_n, coalesce(l->>'type', ''), l->>'head', nullif(l->>'date','')::date,
      coalesce(nullif(l->>'amount','')::numeric, 0), coalesce(nullif(l->>'gst','')::numeric, 0), l->>'billName', l->>'particulars');
  end loop;

  select * into v_row from public.expense_claim where id = v_id;
  return to_jsonb(v_row);
end $$;

create or replace function public.expense_delete_draft(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_row public.expense_claim;
begin
  select * into v_row from public.expense_claim where id = p_id for update;
  if not found or v_row.user_id <> auth.uid() then raise exception 'Claim not found.'; end if;
  if v_row.status <> 'Draft' then raise exception 'Only a draft can be deleted.'; end if;
  delete from public.expense_claim where id = p_id;
  perform public.expense_log('Draft deleted', 'claim', p_id, v_row.number, null);
end $$;

create or replace function public.expense_submit_claim(p_id uuid, p_result text, p_total numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_row public.expense_claim;
  v_ym text := to_char(now() at time zone 'Asia/Kolkata', 'YYMM');
  v_prefix text;
  v_late boolean;
begin
  select * into v_row from public.expense_claim where id = p_id for update;
  if not found or v_row.user_id <> auth.uid() then raise exception 'Claim not found.'; end if;
  if v_row.status <> 'Draft' then raise exception 'This claim is already submitted.'; end if;
  if p_result not in ('Within policy','Variance','Exception') then raise exception 'A blocked claim cannot be submitted.'; end if;
  if coalesce(p_total, 0) <= 0 then raise exception 'The claim total must be above zero.'; end if;

  -- R-04: outstation claims are due 72 hours after the end of the return day (IST). Late claims still go ahead.
  v_late := v_row.card = 'outstation' and v_row.return_date is not null
            and now() > ((v_row.return_date + 1)::timestamp + interval '72 hours') at time zone 'Asia/Kolkata';
  v_prefix := case when v_row.card = 'outstation' then 'OS' else 'LC' end;

  update public.expense_claim set
    number = v_prefix || '-' || v_ym || '-' || lpad(public.expense_next(v_prefix || '-' || v_ym)::text, 4, '0'),
    status = 'Pending', result = p_result, total = p_total, late = v_late, stage = 0,
    submitted_at = now(), updated_at = now()
  where id = p_id returning * into v_row;

  perform public.expense_build_steps('claim', p_id, p_result, v_row.employee_code);
  perform public.expense_log('Submitted', 'claim', p_id, v_row.number, 'Result: ' || p_result || case when v_late then '. Late.' else '' end);
  perform public.expense_notify_step('claim', p_id, 0, v_row.employee_name || ' submitted ' || v_row.number || '.' || case when v_late then ' Submitted late.' else '' end);
  return to_jsonb(v_row);
end $$;

-- R-41 / FRD 6.10: back to the same reviewer if HR or the Finance Controller returned it and neither the
-- amount nor the result changed. Anything else starts again with the Reporting Manager.
create or replace function public.expense_resubmit_claim(p_id uuid, p_result text, p_total numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_row public.expense_claim;
  v_step public.expense_step;
  v_straight boolean;
begin
  select * into v_row from public.expense_claim where id = p_id for update;
  if not found or v_row.user_id <> auth.uid() then raise exception 'Claim not found.'; end if;
  if v_row.status <> 'Returned' then raise exception 'Only a returned claim can be resubmitted.'; end if;
  if p_result not in ('Within policy','Variance','Exception') then raise exception 'A blocked claim cannot be submitted.'; end if;
  if coalesce(p_total, 0) <= 0 then raise exception 'The claim total must be above zero.'; end if;

  select * into v_step from public.expense_step where kind = 'claim' and ref_id = p_id and seq = v_row.returned_stage;
  v_straight := found and v_step.step_role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM')
                and p_total <= coalesce(v_row.returned_total, 0)
                and public.expense_rank(p_result) = public.expense_rank(v_row.returned_result);

  if v_straight then
    update public.expense_step set state = 'pending', acted_by_code = null, acted_by_name = null, acted_at = null, comment = null, checks = null
      where id = v_step.id;
    update public.expense_claim set status = 'Pending', result = p_result, total = p_total, stage = v_row.returned_stage,
      cycle = cycle + 1, updated_at = now() where id = p_id returning * into v_row;
  else
    update public.expense_claim set status = 'Pending', result = p_result, total = p_total, stage = 0,
      cycle = cycle + 1, updated_at = now() where id = p_id returning * into v_row;
    perform public.expense_build_steps('claim', p_id, p_result, v_row.employee_code);
  end if;

  perform public.expense_log('Resubmitted', 'claim', p_id, v_row.number, 'Cycle ' || v_row.cycle || case when v_straight then '. Back to the same reviewer.' else '. Starts again with the Reporting Manager.' end);
  perform public.expense_notify_step('claim', p_id, v_row.stage, v_row.employee_name || ' corrected ' || v_row.number || '. It is back with you.');
  return to_jsonb(v_row);
end $$;

-- ---------------------------------------------------------------------------------------------------
-- Advances and travel requests
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_request_advance(p_amount numeric, p_purpose text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  v_row public.expense_advance;
begin
  if v_me is null then raise exception 'Your profile has no employee code. Contact the administrator.'; end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'Enter an amount above zero.'; end if;
  if btrim(coalesce(p_purpose, '')) = '' then raise exception 'Say what the advance is for.'; end if;
  insert into public.expense_advance (number, user_id, employee_code, employee_name, amount, purpose)
  values ('ADV-' || lpad(public.expense_next('ADV')::text, 4, '0'), auth.uid(), v_me, (select name from public.profiles where id = auth.uid()), p_amount, btrim(p_purpose))
  returning * into v_row;
  perform public.expense_build_steps('advance', v_row.id, null, v_me);
  perform public.expense_log('Advance requested', 'advance', v_row.id, v_row.number, 'Rs ' || p_amount);
  perform public.expense_notify_step('advance', v_row.id, 0, v_row.employee_name || ' requested advance ' || v_row.number || ' of Rs ' || p_amount || '.');
  return to_jsonb(v_row);
end $$;

create or replace function public.expense_resubmit_advance(p_id uuid, p_amount numeric, p_purpose text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_row public.expense_advance;
begin
  select * into v_row from public.expense_advance where id = p_id for update;
  if not found or v_row.user_id <> auth.uid() then raise exception 'Advance not found.'; end if;
  if v_row.status <> 'Returned' then raise exception 'Only a returned advance can be resubmitted.'; end if;
  if coalesce(p_amount, 0) <= 0 or btrim(coalesce(p_purpose, '')) = '' then raise exception 'Enter an amount and a purpose.'; end if;
  update public.expense_advance set amount = p_amount, purpose = btrim(p_purpose), status = 'Requested', stage = 0 where id = p_id returning * into v_row;
  perform public.expense_build_steps('advance', p_id, null, v_row.employee_code);
  perform public.expense_log('Advance resubmitted', 'advance', p_id, v_row.number, 'Rs ' || p_amount);
  perform public.expense_notify_step('advance', p_id, 0, v_row.employee_name || ' corrected advance ' || v_row.number || '.');
  return to_jsonb(v_row);
end $$;

create or replace function public.expense_request_travel(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  v_row public.expense_travel;
  v_own boolean := coalesce((p->'needs'->>'own')::boolean, false);
begin
  if v_me is null then raise exception 'Your profile has no employee code. Contact the administrator.'; end if;
  if coalesce(p->>'fromCity','') = '' or coalesce(p->>'toCity','') = '' then raise exception 'Choose the From and To cities.'; end if;
  if coalesce(p->>'startDate','') = '' or coalesce(p->>'endDate','') = '' then raise exception 'Choose the start and end dates.'; end if;
  if (p->>'endDate')::date < (p->>'startDate')::date then raise exception 'End date is before the start date.'; end if;
  if btrim(coalesce(p->>'purpose','')) = '' then raise exception 'Purpose is required.'; end if;
  insert into public.expense_travel (number, user_id, employee_code, employee_name, from_city, to_city, start_date, end_date, purpose, mode, needs)
  values ('TR-' || lpad(public.expense_next('TR')::text, 4, '0'), auth.uid(), v_me, (select name from public.profiles where id = auth.uid()),
    p->>'fromCity', p->>'toCity', (p->>'startDate')::date, (p->>'endDate')::date, btrim(p->>'purpose'), p->>'mode', coalesce(p->'needs', '{}'::jsonb))
  returning * into v_row;
  perform public.expense_build_steps('travel', v_row.id, case when v_own then 'own' else null end, v_me);
  perform public.expense_log('Travel request sent', 'travel', v_row.id, v_row.number, v_row.from_city || ' to ' || v_row.to_city);
  perform public.expense_notify_step('travel', v_row.id, 0, v_row.employee_name || ' sent travel request ' || v_row.number || '.');
  return to_jsonb(v_row);
end $$;

-- ---------------------------------------------------------------------------------------------------
-- Decide: approve, return or reject the step that is waiting (all three kinds)
-- p_checks: { "points": [true, true, true, true, true], "lines": <number of lines ticked> }
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_decide(p_kind text, p_id uuid, p_action text, p_comment text default null, p_checks jsonb default '{}'::jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  v_name text := (select name from public.profiles where id = auth.uid());
  s public.expense_step;
  v_status text; v_stage integer; v_owner text; v_number text; v_total numeric; v_result text;
  v_nsteps integer; v_nlines integer; v_need integer; v_new integer; v_done boolean := false;
  v_points integer;
begin
  if v_me is null then raise exception 'Your profile has no employee code.'; end if;
  if p_action not in ('approve','return','reject') then raise exception 'Unknown action.'; end if;
  if p_action in ('return','reject') and btrim(coalesce(p_comment, '')) = '' then raise exception 'Add a comment to return or reject.'; end if;
  if p_kind = 'travel' and p_action = 'return' then raise exception 'A travel request is approved or rejected.'; end if;

  if p_kind = 'claim' then
    select status, stage, employee_code, number, total, result into v_status, v_stage, v_owner, v_number, v_total, v_result from public.expense_claim where id = p_id for update;
    if v_status is distinct from 'Pending' then raise exception 'This claim is not waiting for a decision.'; end if;
  elsif p_kind = 'advance' then
    select status, stage, employee_code, number into v_status, v_stage, v_owner, v_number from public.expense_advance where id = p_id for update;
    if v_status is distinct from 'Requested' then raise exception 'This advance is not waiting for a decision.'; end if;
  elsif p_kind = 'travel' then
    select status, stage, employee_code, number into v_status, v_stage, v_owner, v_number from public.expense_travel where id = p_id for update;
    if v_status is distinct from 'Pending' then raise exception 'This request is not waiting for a decision.'; end if;
  else
    raise exception 'Unknown record type.';
  end if;
  if v_owner is null then raise exception 'Record not found.'; end if;
  if v_owner = v_me then raise exception 'You cannot decide your own request.'; end if;

  select * into s from public.expense_step where kind = p_kind and ref_id = p_id and seq = v_stage and state = 'pending';
  if not found then raise exception 'No step is waiting.'; end if;
  if not public.expense_can_act(s) then raise exception 'This step is not yours to decide.'; end if;

  -- R-42: HR and the Finance Controller tick every line and every point before they approve.
  if p_action = 'approve' and p_kind = 'claim' and s.step_role in ('HR','HR_HEAD','FINANCE') then
    select count(*) into v_nlines from public.expense_claim_line where claim_id = p_id;
    select count(*) into v_points from jsonb_array_elements(coalesce(p_checks->'points', '[]'::jsonb)) e where e = 'true'::jsonb;
    if v_points < 5 then raise exception 'Tick all five points of the checklist before you approve.'; end if;
    if coalesce((p_checks->>'lines')::int, 0) < v_nlines then raise exception 'Tick every expense line before you approve.'; end if;
  end if;
  if p_action = 'approve' and p_kind = 'advance' and s.step_role = 'FINANCE' and s.label like '%in-depth%' then
    select count(*) into v_points from jsonb_array_elements(coalesce(p_checks->'points', '[]'::jsonb)) e where e = 'true'::jsonb;
    if v_points < 3 then raise exception 'Tick all three points of the in-depth check.'; end if;
  end if;

  update public.expense_step set
    state = case p_action when 'approve' then 'approved' when 'return' then 'returned' else 'rejected' end,
    acted_by_code = v_me, acted_by_name = v_name, acted_at = now(), comment = nullif(btrim(coalesce(p_comment, '')), ''),
    checks = case when p_action = 'approve' then nullif(p_checks, '{}'::jsonb) else null end
  where id = s.id;

  select count(*) into v_nsteps from public.expense_step where kind = p_kind and ref_id = p_id;

  if p_action = 'approve' then
    v_new := v_stage + 1;
    if p_kind = 'claim' then
      v_done := v_new >= v_nsteps;
      update public.expense_claim set stage = v_new, status = case when v_done then 'Passed' else 'Pending' end, updated_at = now() where id = p_id;
      if v_done then
        perform public.expense_notify(v_owner, v_number || ' has been passed for payment.', 'claim', p_id);
        perform public.expense_notify_role('FINANCE', v_number || ' is passed. Ready to pay.', 'claim', p_id);
      else
        perform public.expense_notify_step('claim', p_id, v_new, 'New claim ' || v_number || ' is waiting for your decision.');
      end if;
    elsif p_kind = 'advance' then
      v_done := v_new >= v_nsteps - 1;     -- the last step, issue, is done with expense_pay
      update public.expense_advance set stage = v_new, status = case when v_done then 'Approved' else 'Requested' end where id = p_id;
      if v_done then
        perform public.expense_notify_role('FINANCE', 'Advance ' || v_number || ' is approved. Ready to issue.', 'advance', p_id);
      else
        perform public.expense_notify_step('advance', p_id, v_new, 'Advance ' || v_number || ' is waiting for your decision.');
      end if;
    else
      v_done := v_new >= v_nsteps;
      update public.expense_travel set stage = v_new, status = case when v_done then 'Approved' else 'Pending' end where id = p_id;
      if v_done then
        perform public.expense_notify(v_owner, 'Travel request ' || v_number || ' approved. You can book now.', 'travel', p_id);
      else
        perform public.expense_notify_step('travel', p_id, v_new, 'Travel request ' || v_number || ' is waiting for your decision.');
      end if;
    end if;
  elsif p_action = 'return' then
    if p_kind = 'claim' then
      update public.expense_claim set status = 'Returned', returned_stage = v_stage, returned_total = v_total, returned_result = v_result, updated_at = now() where id = p_id;
    else
      update public.expense_advance set status = 'Returned', returned_stage = v_stage where id = p_id;
    end if;
    perform public.expense_notify(v_owner, v_number || ' was returned: ' || p_comment, p_kind, p_id);
  else
    if p_kind = 'claim' then update public.expense_claim set status = 'Rejected', updated_at = now() where id = p_id;
    elsif p_kind = 'advance' then update public.expense_advance set status = 'Rejected' where id = p_id;
    else update public.expense_travel set status = 'Rejected', decision_note = p_comment where id = p_id; end if;
    perform public.expense_notify(v_owner, v_number || ' was rejected: ' || p_comment, p_kind, p_id);
  end if;

  perform public.expense_log(case p_action when 'approve' then 'Approved' when 'return' then 'Returned' else 'Rejected' end,
    p_kind, p_id, v_number, s.label || coalesce(': ' || nullif(btrim(coalesce(p_comment, '')), ''), ''));
end $$;

create or replace function public.expense_notify_role(p_role text, p_message text, p_kind text, p_id uuid) returns void
language sql security definer set search_path = public as $$
  insert into public.expense_notification (employee_code, message, ref_kind, ref_id)
  select m.employee_code, p_message, p_kind, p_id from public.expense_role_member m where m.role = p_role
$$;

-- ---------------------------------------------------------------------------------------------------
-- Payment (R-47, R-48, R-50): only the Finance Controller, only a Passed claim or an Approved advance
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_pay(p_kind text, p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  c public.expense_claim;
  a public.expense_advance;
  adv record;
  v_balance numeric; v_after numeric; v_apply numeric; v_left numeric; v_take numeric;
  v_ref text;
begin
  if not public.expense_has_role('FINANCE') then raise exception 'Only the Finance Controller can release payment.'; end if;

  if p_kind = 'claim' then
    select * into c from public.expense_claim where id = p_id for update;
    if not found or c.status <> 'Passed' then raise exception 'Only a Passed claim can be paid.'; end if;
    if c.employee_code = v_me then raise exception 'You cannot pay your own claim.'; end if;
    select coalesce(sum(issued - adjusted), 0) into v_balance from public.expense_advance where employee_code = c.employee_code and status = 'Issued';
    v_after := c.total - c.ticket_paid - c.hotel_paid;
    v_apply := least(greatest(v_balance, 0), greatest(v_after, 0));
    v_left := v_apply;
    for adv in select id, issued - adjusted as open from public.expense_advance
               where employee_code = c.employee_code and status = 'Issued' and issued - adjusted > 0 order by requested_at loop
      exit when v_left <= 0;
      v_take := least(adv.open, v_left);
      update public.expense_advance set adjusted = adjusted + v_take where id = adv.id;
      v_left := v_left - v_take;
    end loop;
    v_ref := 'PAY-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMM') || '-' || lpad(public.expense_next('PAY-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMM'))::text, 4, '0');
    update public.expense_claim set status = 'Paid', payment_ref = v_ref, paid_at = now(), advance_applied = v_apply, net_payable = v_after - v_apply, updated_at = now()
      where id = p_id returning * into c;
    perform public.expense_notify(c.employee_code, c.number || ' paid: Rs ' || c.net_payable || ' (ref ' || v_ref || ').', 'claim', p_id);
    perform public.expense_log('Paid', 'claim', p_id, c.number, 'Ref ' || v_ref || '. Net Rs ' || c.net_payable || ', advance applied Rs ' || v_apply);
    return to_jsonb(c);
  elsif p_kind = 'advance' then
    select * into a from public.expense_advance where id = p_id for update;
    if not found or a.status <> 'Approved' then raise exception 'Only an approved advance can be issued.'; end if;
    if a.employee_code = v_me then raise exception 'You cannot issue your own advance.'; end if;
    update public.expense_step set state = 'approved', acted_by_code = v_me, acted_by_name = (select name from public.profiles where id = auth.uid()), acted_at = now()
      where kind = 'advance' and ref_id = p_id and state = 'pending';
    update public.expense_advance set status = 'Issued', issued = amount, issued_at = now(), stage = stage + 1 where id = p_id returning * into a;
    perform public.expense_notify(a.employee_code, 'Advance ' || a.number || ' of Rs ' || a.amount || ' has been issued.', 'advance', p_id);
    perform public.expense_log('Advance issued', 'advance', p_id, a.number, 'Rs ' || a.amount);
    return to_jsonb(a);
  end if;
  raise exception 'Unknown record type.';
end $$;

-- ---------------------------------------------------------------------------------------------------
-- Inbox: everything waiting for the signed-in person (manager steps, role steps, ready to pay)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_inbox() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.since), '[]'::jsonb) from (
    select 'claim' as kind, c.id, c.number, c.employee_code, c.employee_name, c.grade, c.card as sub, c.purpose, c.total as amount,
           c.result, c.late, st.label as step_label, st.step_role, c.stage, c.cycle, 'decide' as todo, coalesce(c.updated_at, c.submitted_at) as since
    from public.expense_claim c
    join public.expense_step st on st.kind = 'claim' and st.ref_id = c.id and st.seq = c.stage and st.state = 'pending'
    where c.status = 'Pending' and public.expense_can_act(st) and c.employee_code <> public.expense_my_code()
    union all
    select 'advance', a.id, a.number, a.employee_code, a.employee_name, public.expense_grade_of(a.employee_code), null, a.purpose, a.amount,
           null, false, st.label, st.step_role, a.stage, 1, 'decide', a.requested_at
    from public.expense_advance a
    join public.expense_step st on st.kind = 'advance' and st.ref_id = a.id and st.seq = a.stage and st.state = 'pending'
    where a.status = 'Requested' and public.expense_can_act(st) and a.employee_code <> public.expense_my_code()
    union all
    select 'travel', t.id, t.number, t.employee_code, t.employee_name, public.expense_grade_of(t.employee_code), null, t.purpose, null,
           null, false, st.label, st.step_role, t.stage, 1, 'decide', t.created_at
    from public.expense_travel t
    join public.expense_step st on st.kind = 'travel' and st.ref_id = t.id and st.seq = t.stage and st.state = 'pending'
    where t.status = 'Pending' and public.expense_can_act(st) and t.employee_code <> public.expense_my_code()
    union all
    select 'claim', c.id, c.number, c.employee_code, c.employee_name, c.grade, c.card, c.purpose, c.total,
           c.result, c.late, 'Release payment', 'FINANCE', c.stage, c.cycle, 'pay', c.updated_at
    from public.expense_claim c
    where c.status = 'Passed' and public.expense_has_role('FINANCE') and c.employee_code <> public.expense_my_code()
    union all
    select 'advance', a.id, a.number, a.employee_code, a.employee_name, public.expense_grade_of(a.employee_code), null, a.purpose, a.amount,
           null, false, 'Issue advance', 'FINANCE', a.stage, 1, 'pay', a.requested_at
    from public.expense_advance a
    where a.status = 'Approved' and public.expense_has_role('FINANCE') and a.employee_code <> public.expense_my_code()
  ) x
$$;

-- ---------------------------------------------------------------------------------------------------
-- Access (BRD R-55). Reads go straight to the tables; every write goes through the functions above.
-- ---------------------------------------------------------------------------------------------------
alter table public.expense_role_member enable row level security;
alter table public.expense_counter enable row level security;
alter table public.expense_claim enable row level security;
alter table public.expense_claim_line enable row level security;
alter table public.expense_advance enable row level security;
alter table public.expense_travel enable row level security;
alter table public.expense_step enable row level security;
alter table public.expense_notification enable row level security;
alter table public.expense_audit enable row level security;

drop policy if exists expense_role_member_select on public.expense_role_member;
create policy expense_role_member_select on public.expense_role_member for select to authenticated using (public.expense_is_reviewer());

drop policy if exists expense_claim_select on public.expense_claim;
create policy expense_claim_select on public.expense_claim for select to authenticated using (public.expense_can_see('claim', id, user_id));

drop policy if exists expense_claim_line_select on public.expense_claim_line;
create policy expense_claim_line_select on public.expense_claim_line for select to authenticated
  using (exists (select 1 from public.expense_claim c where c.id = claim_id and public.expense_can_see('claim', c.id, c.user_id)));

drop policy if exists expense_advance_select on public.expense_advance;
create policy expense_advance_select on public.expense_advance for select to authenticated using (public.expense_can_see('advance', id, user_id));

drop policy if exists expense_travel_select on public.expense_travel;
create policy expense_travel_select on public.expense_travel for select to authenticated using (public.expense_can_see('travel', id, user_id));

drop policy if exists expense_step_select on public.expense_step;
create policy expense_step_select on public.expense_step for select to authenticated using (
  case kind
    when 'claim' then exists (select 1 from public.expense_claim c where c.id = ref_id and public.expense_can_see('claim', c.id, c.user_id))
    when 'advance' then exists (select 1 from public.expense_advance a where a.id = ref_id and public.expense_can_see('advance', a.id, a.user_id))
    else exists (select 1 from public.expense_travel t where t.id = ref_id and public.expense_can_see('travel', t.id, t.user_id))
  end);

drop policy if exists expense_notification_select on public.expense_notification;
create policy expense_notification_select on public.expense_notification for select to authenticated using (employee_code = public.expense_my_code());

drop policy if exists expense_audit_select on public.expense_audit;
create policy expense_audit_select on public.expense_audit for select to authenticated using (
  public.expense_is_reviewer()
  or case ref_kind
       when 'claim' then exists (select 1 from public.expense_claim c where c.id = ref_id and c.user_id = auth.uid())
       when 'advance' then exists (select 1 from public.expense_advance a where a.id = ref_id and a.user_id = auth.uid())
       when 'travel' then exists (select 1 from public.expense_travel t where t.id = ref_id and t.user_id = auth.uid())
       else false end);

revoke all on public.expense_role_member, public.expense_counter, public.expense_claim, public.expense_claim_line, public.expense_advance,
  public.expense_travel, public.expense_step, public.expense_notification, public.expense_audit from anon, authenticated;
grant select on public.expense_role_member, public.expense_claim, public.expense_claim_line, public.expense_advance,
  public.expense_travel, public.expense_step, public.expense_notification, public.expense_audit to authenticated;
-- Marking notices as read is the only direct write.
grant update (read) on public.expense_notification to authenticated;
drop policy if exists expense_notification_update on public.expense_notification;
create policy expense_notification_update on public.expense_notification for update to authenticated
  using (employee_code = public.expense_my_code()) with check (employee_code = public.expense_my_code());

-- Function access. Only expense_* functions are touched. Internal helpers (build_steps, log, notify,
-- next, notify_role, notify_step) stay closed to app users: they are called only from the functions below.
do $$
declare
  f text;
  open_fns text[] := array[
    'expense_get_profile','expense_save_claim','expense_delete_draft','expense_submit_claim','expense_resubmit_claim',
    'expense_request_advance','expense_resubmit_advance','expense_request_travel','expense_decide','expense_pay','expense_inbox',
    -- used inside the row level security policies, so the signed-in user needs them
    'expense_my_code','expense_has_role','expense_is_admin','expense_is_reviewer','expense_can_see','expense_can_act'
  ];
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'expense\_%' loop
    execute 'revoke execute on function ' || f || ' from public, anon, authenticated';
  end loop;
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname = any (open_fns) loop
    execute 'grant execute on function ' || f || ' to authenticated';
  end loop;
end $$;

-- Check after running:
--   select role, employee_code, note from public.expense_role_member order by role;
--   select public.expense_get_profile();   -- run as a signed-in user, from the app
