-- Expense claims: two Accounts levels and a "Payment done" step.
--
-- Route of a claim (advances and travel requests do not change):
--   0  Reporting Manager                (MD when the HR file has no manager)
--   1  HR            when the claim is within policy
--      HR Head       when the claim is against policy (Variance or Exception)
--   2  Accounts Level 1   checks every line and the five points
--   3  Accounts Level 2   approves
--   4  Accounts Level 1   payment: enters the UTR / reference and marks "Payment done". The claim closes as Paid.
--
-- After Accounts Level 2 approves, the claim is "Passed" (approved, waiting for payment).
-- The person who approved at Accounts Level 1 cannot also approve at Level 2 on the same claim.
-- HR, HR Head, Accounts Level 1 and Accounts Level 2 are teams. The Super Admin picks the people
-- in Expense > Approval Teams. Any one person in the team can act on the step.
--
-- Run this whole file in the Supabase SQL editor after 20261214120000_expense_claim_route_hr_accounts.sql.
-- Nothing here deletes a claim. Claims already in the system move to the new route (section 7).

begin;

-- ---------------------------------------------------------------------------------------------------
-- 1. New roles, step kind and payment details
-- ---------------------------------------------------------------------------------------------------
alter table public.expense_role_member drop constraint if exists expense_role_member_role_check;
alter table public.expense_role_member add constraint expense_role_member_role_check
  check (role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM','MD','MD_DELEGATE','GM','VP_SALES','HOD','EXPENSE_ADMIN',
                  'ACCOUNTS','ACCOUNTS_L1','ACCOUNTS_L2'));

-- Anyone in the old single Accounts team becomes Accounts Level 1. Change it in Approval Teams.
insert into public.expense_role_member (role, employee_code, note)
  select 'ACCOUNTS_L1', employee_code, 'Moved from Accounts' from public.expense_role_member where role = 'ACCOUNTS'
  on conflict do nothing;

-- 'approve' steps are decided with approve / return / reject. A 'payment' step is closed with Payment done.
alter table public.expense_step add column if not exists step_kind text not null default 'approve';
alter table public.expense_step drop constraint if exists expense_step_step_kind_check;
alter table public.expense_step add constraint expense_step_step_kind_check check (step_kind in ('approve','payment'));

alter table public.expense_claim add column if not exists payment_mode text;
alter table public.expense_claim add column if not exists payment_date date;
alter table public.expense_claim add column if not exists payment_note text;
alter table public.expense_claim add column if not exists paid_by_code text;
alter table public.expense_claim add column if not exists paid_by_name text;

-- Accounts Level 1 and Level 2 read every claim, like HR.
create or replace function public.expense_is_reviewer() returns boolean
language sql stable security definer set search_path = public as $$
  select public.expense_is_admin() or exists (
    select 1 from public.expense_role_member m
    where m.employee_code = public.expense_my_code()
      and m.role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM','MD','MD_DELEGATE','ACCOUNTS','ACCOUNTS_L1','ACCOUNTS_L2')
  )
$$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Route
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_build_steps(p_kind text, p_id uuid, p_result text, p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_seq integer := 0;
  v_rm text := public.expense_manager_of(p_code);
  v_against boolean := p_result in ('Variance','Exception');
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
    insert into public.expense_step (kind, ref_id, seq, label, step_role)
      values (p_kind, p_id, v_seq, case when v_against then 'HR Head' else 'HR' end,
              public.expense_role_or_md(case when v_against then 'HR_HEAD' else 'HR' end, p_code));
    insert into public.expense_step (kind, ref_id, seq, label, step_role)
      values (p_kind, p_id, v_seq + 1, 'Accounts Level 1', public.expense_role_or_md('ACCOUNTS_L1', p_code));
    insert into public.expense_step (kind, ref_id, seq, label, step_role)
      values (p_kind, p_id, v_seq + 2, 'Accounts Level 2', public.expense_role_or_md('ACCOUNTS_L2', p_code));
    insert into public.expense_step (kind, ref_id, seq, label, step_role, step_kind)
      values (p_kind, p_id, v_seq + 3, 'Payment (Accounts Level 1)', public.expense_role_or_md('ACCOUNTS_L1', p_code), 'payment');

  elsif p_kind = 'advance' then
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'Finance Controller (in-depth check)', public.expense_role_or_md('FINANCE', p_code));
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq + 1, 'AGM Accounts', 'AGM');
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq + 2, 'Finance Controller (issue)', 'FINANCE');

  elsif p_kind = 'travel' and p_result = 'own' then
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values (p_kind, p_id, v_seq, 'HOD', 'HOD');
  end if;
end $$;

-- A claim returned by HR, HR Head or Accounts goes straight back to the same team when the amount
-- did not go up and the result did not change. Anything else starts again with the Reporting Manager.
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
  v_straight := found and v_step.step_role in ('HR','HR_HEAD','ACCOUNTS','ACCOUNTS_L1','ACCOUNTS_L2','FINANCE','FINANCE_HOD','AGM')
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
-- 3. Decide: approve, return or reject the step that is waiting.
--    HR, HR Head and Accounts Level 1 tick every line and the five points. Accounts Level 2 approves only,
--    and cannot be the person who approved at Level 1. After Level 2 the claim is Passed and waits for payment.
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_decide(p_kind text, p_id uuid, p_action text, p_comment text default null, p_checks jsonb default '{}'::jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  v_name text := (select name from public.profiles where id = auth.uid());
  s public.expense_step;
  nx public.expense_step;
  v_status text; v_stage integer; v_owner text; v_number text; v_total numeric; v_result text;
  v_nsteps integer; v_nlines integer; v_new integer; v_done boolean := false;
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
  if s.step_kind = 'payment' then raise exception 'This step is closed with Payment done.'; end if;
  if not public.expense_can_act(s) then raise exception 'This step is not yours to decide.'; end if;

  if p_action = 'approve' and p_kind = 'claim' and s.step_role in ('HR','HR_HEAD','ACCOUNTS','ACCOUNTS_L1','FINANCE') then
    select count(*) into v_nlines from public.expense_claim_line where claim_id = p_id;
    select count(*) into v_points from jsonb_array_elements(coalesce(p_checks->'points', '[]'::jsonb)) e where e = 'true'::jsonb;
    if v_points < 5 then raise exception 'Tick all five points of the checklist before you approve.'; end if;
    if coalesce((p_checks->>'lines')::int, 0) < v_nlines then raise exception 'Tick every expense line before you approve.'; end if;
  end if;
  -- Two different people at the two Accounts levels.
  if p_action = 'approve' and p_kind = 'claim' and s.step_role = 'ACCOUNTS_L2' and exists (
       select 1 from public.expense_step x where x.kind = 'claim' and x.ref_id = p_id and x.step_role = 'ACCOUNTS_L1'
         and x.step_kind = 'approve' and x.state = 'approved' and x.acted_by_code = v_me) then
    raise exception 'You approved this claim at Accounts Level 1. Another member of Accounts Level 2 must approve it.';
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
      select * into nx from public.expense_step where kind = 'claim' and ref_id = p_id and seq = v_new;
      if not found then
        -- Old route with no payment step: the claim is complete.
        update public.expense_claim set stage = v_new, status = 'Passed', updated_at = now() where id = p_id;
        perform public.expense_notify(v_owner, v_number || ' is approved.', 'claim', p_id);
      elsif nx.step_kind = 'payment' then
        update public.expense_claim set stage = v_new, status = 'Passed', updated_at = now() where id = p_id;
        perform public.expense_notify(v_owner, v_number || ' is approved by Accounts. Payment is in process.', 'claim', p_id);
        perform public.expense_notify_step('claim', p_id, v_new, v_number || ' is approved by Accounts Level 2. Make the payment and mark it done.');
      else
        update public.expense_claim set stage = v_new, status = 'Pending', updated_at = now() where id = p_id;
        perform public.expense_notify_step('claim', p_id, v_new, 'Claim ' || v_number || ' is waiting for your decision.');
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

-- ---------------------------------------------------------------------------------------------------
-- 4. Payment done. Claims: Accounts Level 1, on a Passed claim, with the bank reference.
--    p_details: {"reference": "UTR...", "mode": "NEFT", "date": "2026-12-15", "note": "..."}
--    Advances: the Finance Controller issues, as before (p_details is not used).
-- ---------------------------------------------------------------------------------------------------
drop function if exists public.expense_pay(text, uuid);

create or replace function public.expense_pay(p_kind text, p_id uuid, p_details jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_me text := public.expense_my_code();
  v_name text := (select name from public.profiles where id = auth.uid());
  c public.expense_claim;
  a public.expense_advance;
  s public.expense_step;
  adv record;
  v_balance numeric; v_after numeric; v_apply numeric; v_left numeric; v_take numeric;
  v_ref text := nullif(btrim(coalesce(p_details->>'reference', '')), '');
  v_mode text := nullif(btrim(coalesce(p_details->>'mode', '')), '');
  v_date date := coalesce(nullif(p_details->>'date', '')::date, (now() at time zone 'Asia/Kolkata')::date);
  v_note text := nullif(btrim(coalesce(p_details->>'note', '')), '');
begin
  if v_me is null then raise exception 'Your profile has no employee code.'; end if;

  if p_kind = 'claim' then
    select * into c from public.expense_claim where id = p_id for update;
    if not found or c.status <> 'Passed' then raise exception 'Only a claim approved by Accounts Level 2 can be paid.'; end if;
    if c.employee_code = v_me then raise exception 'You cannot pay your own claim.'; end if;
    select * into s from public.expense_step where kind = 'claim' and ref_id = p_id and step_kind = 'payment' and state = 'pending';
    if not found then raise exception 'This claim has no payment step waiting.'; end if;
    if not public.expense_can_act(s) then raise exception 'Only Accounts Level 1 can mark the payment done.'; end if;
    if v_ref is null then raise exception 'Enter the payment reference (UTR or cheque number).'; end if;
    if v_mode is null or v_mode not in ('NEFT','RTGS','IMPS','Cheque','Cash','With salary') then raise exception 'Choose the payment mode.'; end if;
    if v_date > (now() at time zone 'Asia/Kolkata')::date then raise exception 'Payment date cannot be in the future.'; end if;

    -- Company-paid ticket and hotel come off; then the open advance balance is adjusted (R-50).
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

    update public.expense_step set state = 'approved', acted_by_code = v_me, acted_by_name = v_name, acted_at = now(),
      comment = coalesce(v_note, v_mode || ' · ' || v_ref) where id = s.id;
    update public.expense_claim set status = 'Paid', stage = s.seq + 1, payment_ref = v_ref, payment_mode = v_mode, payment_date = v_date,
      payment_note = v_note, paid_by_code = v_me, paid_by_name = v_name, paid_at = now(),
      advance_applied = v_apply, net_payable = v_after - v_apply, updated_at = now()
      where id = p_id returning * into c;
    perform public.expense_notify(c.employee_code, c.number || ' paid: Rs ' || c.net_payable || ' by ' || v_mode || ' (ref ' || v_ref || ').', 'claim', p_id);
    perform public.expense_log('Payment done', 'claim', p_id, c.number,
      v_mode || ' ref ' || v_ref || ' on ' || to_char(v_date, 'DD Mon YYYY') || '. Net Rs ' || c.net_payable || ', advance adjusted Rs ' || v_apply);
    return to_jsonb(c);

  elsif p_kind = 'advance' then
    if not public.expense_has_role('FINANCE') then raise exception 'Only the Finance Controller can issue an advance.'; end if;
    select * into a from public.expense_advance where id = p_id for update;
    if not found or a.status <> 'Approved' then raise exception 'Only an approved advance can be issued.'; end if;
    if a.employee_code = v_me then raise exception 'You cannot issue your own advance.'; end if;
    update public.expense_step set state = 'approved', acted_by_code = v_me, acted_by_name = v_name, acted_at = now()
      where kind = 'advance' and ref_id = p_id and state = 'pending';
    update public.expense_advance set status = 'Issued', issued = amount, issued_at = now(), stage = stage + 1 where id = p_id returning * into a;
    perform public.expense_notify(a.employee_code, 'Advance ' || a.number || ' of Rs ' || a.amount || ' has been issued.', 'advance', p_id);
    perform public.expense_log('Advance issued', 'advance', p_id, a.number, 'Rs ' || a.amount);
    return to_jsonb(a);
  end if;
  raise exception 'Unknown record type.';
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Inbox: steps to decide, claims to pay (Accounts Level 1), advances to issue (Finance Controller)
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_inbox() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.since), '[]'::jsonb) from (
    select 'claim' as kind, c.id, c.number, c.employee_code, c.employee_name, c.grade, c.card as sub, c.purpose, c.total as amount,
           c.result, c.late, st.label as step_label, st.step_role, c.stage, c.cycle, 'decide' as todo, coalesce(c.updated_at, c.submitted_at) as since
    from public.expense_claim c
    join public.expense_step st on st.kind = 'claim' and st.ref_id = c.id and st.seq = c.stage and st.state = 'pending' and st.step_kind = 'approve'
    where c.status = 'Pending' and public.expense_can_act(st) and c.employee_code <> public.expense_my_code()
    union all
    select 'claim', c.id, c.number, c.employee_code, c.employee_name, c.grade, c.card, c.purpose,
           c.total - c.ticket_paid - c.hotel_paid, c.result, c.late, st.label, st.step_role, c.stage, c.cycle, 'pay', c.updated_at
    from public.expense_claim c
    join public.expense_step st on st.kind = 'claim' and st.ref_id = c.id and st.seq = c.stage and st.state = 'pending' and st.step_kind = 'payment'
    where c.status = 'Passed' and public.expense_can_act(st) and c.employee_code <> public.expense_my_code()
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
    select 'advance', a.id, a.number, a.employee_code, a.employee_name, public.expense_grade_of(a.employee_code), null, a.purpose, a.amount,
           null, false, 'Issue advance', 'FINANCE', a.stage, 1, 'pay', a.requested_at
    from public.expense_advance a
    where a.status = 'Approved' and public.expense_has_role('FINANCE') and a.employee_code <> public.expense_my_code()
  ) x
$$;

-- ---------------------------------------------------------------------------------------------------
-- 6. Super Admin: the four teams, and every claim with who it waits with
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_admin_team() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.expense_is_admin() then raise exception 'Only the Super Admin can see the approval teams.'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object('role', m.role, 'employeeCode', m.employee_code, 'name', public.expense_name_of(m.employee_code))
                              order by m.role, m.employee_code), '[]'::jsonb)
    from public.expense_role_member m where m.role in ('HR','HR_HEAD','ACCOUNTS_L1','ACCOUNTS_L2')
  );
end $$;

-- p: {"HR": [...codes], "HR_HEAD": [...], "ACCOUNTS_L1": [...], "ACCOUNTS_L2": [...]}
create or replace function public.expense_admin_save_team(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_role text;
  v_codes text[];
  v_missing text;
begin
  if not public.expense_is_admin() then raise exception 'Only the Super Admin can change the approval teams.'; end if;

  foreach v_role in array array['HR','HR_HEAD','ACCOUNTS_L1','ACCOUNTS_L2'] loop
    continue when not (p ? v_role);
    select coalesce(array_agg(distinct upper(btrim(c))), '{}') into v_codes
    from jsonb_array_elements_text(coalesce(p->v_role, '[]'::jsonb)) c where btrim(c) <> '';

    select string_agg(c, ', ') into v_missing from unnest(v_codes) c
    where not exists (select 1 from public.profiles pr where upper(btrim(pr.employee_id)) = c);
    if v_missing is not null then raise exception 'No portal login for employee code %.', v_missing; end if;

    delete from public.expense_role_member where role = v_role and not (employee_code = any (v_codes));
    insert into public.expense_role_member (role, employee_code, note)
      select v_role, c, 'Set by Super Admin' from unnest(v_codes) c
      on conflict do nothing;

    perform public.expense_log('Approval team saved', 'team', null, v_role,
      coalesce(nullif(array_to_string(v_codes, ', '), ''), 'Nobody'));
  end loop;
end $$;

create or replace function public.expense_admin_claims() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.expense_is_admin() then raise exception 'Only the Super Admin can see every claim.'; end if;
  return (
    select coalesce(jsonb_agg(x order by x.submitted_at desc), '[]'::jsonb) from (
      select c.id, c.number, c.employee_code, c.employee_name, c.grade, c.card, c.purpose, c.total, c.result, c.late,
             c.status, c.stage, c.cycle, c.submitted_at, c.updated_at, c.payment_ref, c.payment_mode, c.payment_date, c.net_payable,
             st.label as step_label, st.step_role, st.step_kind,
             case when c.status in ('Pending','Passed') then
               case when st.approver_code is not null then coalesce(public.expense_name_of(st.approver_code), st.approver_code)
               else (select string_agg(coalesce(public.expense_name_of(m.employee_code), m.employee_code), ', ' order by m.employee_code)
                     from public.expense_role_member m
                     where m.role = st.step_role or (st.step_role = 'MD' and m.role = 'MD_DELEGATE'))
               end
             end as waiting_with,
             (select max(s2.acted_at) from public.expense_step s2 where s2.kind = 'claim' and s2.ref_id = c.id) as last_action_at
      from public.expense_claim c
      left join public.expense_step st on st.kind = 'claim' and st.ref_id = c.id
        and st.seq = case when c.status = 'Returned' then c.returned_stage else c.stage end
      where c.status <> 'Draft'
    ) x
  );
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 7. Claims already in the system move to the new route
-- ---------------------------------------------------------------------------------------------------
do $$
declare
  r record;
begin
  -- Pending or returned at or before the old single "Accounts" step: replace it with L1, L2 and Payment.
  for r in select s.id as step_id, s.ref_id, s.seq from public.expense_step s
           join public.expense_claim c on c.id = s.ref_id
           where s.kind = 'claim' and s.step_role = 'ACCOUNTS' and s.state = 'pending' and c.status in ('Pending','Returned') loop
    delete from public.expense_step where id = r.step_id;
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values ('claim', r.ref_id, r.seq, 'Accounts Level 1', 'ACCOUNTS_L1');
    insert into public.expense_step (kind, ref_id, seq, label, step_role) values ('claim', r.ref_id, r.seq + 1, 'Accounts Level 2', 'ACCOUNTS_L2');
    insert into public.expense_step (kind, ref_id, seq, label, step_role, step_kind) values ('claim', r.ref_id, r.seq + 2, 'Payment (Accounts Level 1)', 'ACCOUNTS_L1', 'payment');
  end loop;

  -- Passed under the old route (no payment step yet): add the payment step so Accounts Level 1 can close it.
  for r in select c.id, (select coalesce(max(seq), -1) from public.expense_step s where s.kind = 'claim' and s.ref_id = c.id) as last_seq
           from public.expense_claim c
           where c.status = 'Passed'
             and not exists (select 1 from public.expense_step s where s.kind = 'claim' and s.ref_id = c.id and s.step_kind = 'payment') loop
    insert into public.expense_step (kind, ref_id, seq, label, step_role, step_kind) values ('claim', r.id, r.last_seq + 1, 'Payment (Accounts Level 1)', 'ACCOUNTS_L1', 'payment');
    update public.expense_claim set stage = r.last_seq + 1 where id = r.id;
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 8. Access
-- ---------------------------------------------------------------------------------------------------
revoke execute on function public.expense_pay(text, uuid, jsonb) from public, anon;
grant execute on function public.expense_pay(text, uuid, jsonb) to authenticated;
-- create or replace keeps the grants of the other functions.

commit;

-- Check after running:
--   select role, employee_code, note from public.expense_role_member where role in ('HR','HR_HEAD','ACCOUNTS_L1','ACCOUNTS_L2') order by 1, 2;
--   select c.number, c.status, c.stage, s.seq, s.label, s.step_role, s.step_kind, s.state
--     from public.expense_claim c join public.expense_step s on s.kind = 'claim' and s.ref_id = c.id order by c.number, s.seq;
