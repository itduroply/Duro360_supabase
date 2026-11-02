-- Expense claims: new approval route, Accounts team, and a Super Admin view of every claim.
--
-- Route of a claim (advances and travel requests do not change):
--   Within policy          Reporting Manager -> HR       -> Accounts
--   Variance or Exception  Reporting Manager -> HR Head  -> Accounts
-- Accounts approval is final: the claim becomes Passed and nothing more is needed.
-- No Variance approver, MD, Finance Controller, Finance HOD or AGM step on a claim any more.
--
-- HR, HR Head and Accounts are teams. The Super Admin picks the people in the Expense
-- "Approval Teams" page. Any one person in the team can decide the step.
-- A claim waits with the whole team, so a change of team moves waiting claims at once.
--
-- Unchanged: no Reporting Manager in the HR file -> the MD takes the first step; a claimant who is
-- the only member of a team -> the MD takes that step (R-45); nobody decides their own claim (R-37).
--
-- Run this whole file in the Supabase SQL editor after 20261209120000_expense_module.sql.
-- Nothing here deletes a claim. On 14 Dec 2026 there were no claims in the table.

-- ---------------------------------------------------------------------------------------------------
-- 1. The Accounts team is a new role
-- ---------------------------------------------------------------------------------------------------
alter table public.expense_role_member drop constraint if exists expense_role_member_role_check;
alter table public.expense_role_member add constraint expense_role_member_role_check
  check (role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM','MD','MD_DELEGATE','GM','VP_SALES','HOD','EXPENSE_ADMIN','ACCOUNTS'));

-- Accounts reads every claim, like HR.
create or replace function public.expense_is_reviewer() returns boolean
language sql stable security definer set search_path = public as $$
  select public.expense_is_admin() or exists (
    select 1 from public.expense_role_member m
    where m.employee_code = public.expense_my_code() and m.role in ('HR','HR_HEAD','FINANCE','FINANCE_HOD','AGM','MD','MD_DELEGATE','ACCOUNTS')
  )
$$;

-- Name for an employee code: HR file first, then the portal profile.
create or replace function public.expense_name_of(p_code text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select nullif(btrim(h.full_name), '') from public.hr_users h where upper(btrim(h.employee_id)) = upper(btrim(p_code)) limit 1),
    (select nullif(btrim(p.name), '') from public.profiles p where upper(btrim(p.employee_id)) = upper(btrim(p_code)) limit 1)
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
    -- HR, or the HR Head when the claim is against policy.
    insert into public.expense_step (kind, ref_id, seq, label, step_role)
      values (p_kind, p_id, v_seq, case when v_against then 'HR Head' else 'HR' end,
              public.expense_role_or_md(case when v_against then 'HR_HEAD' else 'HR' end, p_code));
    v_seq := v_seq + 1;

    -- Accounts. Their approval is the last one.
    insert into public.expense_step (kind, ref_id, seq, label, step_role)
      values (p_kind, p_id, v_seq, 'Accounts', public.expense_role_or_md('ACCOUNTS', p_code));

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
  v_straight := found and v_step.step_role in ('HR','HR_HEAD','ACCOUNTS','FINANCE','FINANCE_HOD','AGM')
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
-- 3. Decide. Same as before, except: Accounts ticks the checklist like HR, and the Accounts approval
--    closes the claim (Passed) with no payment step.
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

  -- R-42: HR, HR Head and Accounts tick every line and every point before they approve.
  if p_action = 'approve' and p_kind = 'claim' and s.step_role in ('HR','HR_HEAD','ACCOUNTS','FINANCE') then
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
        perform public.expense_notify(v_owner, v_number || ' is approved by Accounts. The claim is complete.', 'claim', p_id);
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

-- ---------------------------------------------------------------------------------------------------
-- 4. Inbox. Same as before, without "Release payment" for claims (Accounts approval is final).
--    Advances keep their issue step.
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
    select 'advance', a.id, a.number, a.employee_code, a.employee_name, public.expense_grade_of(a.employee_code), null, a.purpose, a.amount,
           null, false, 'Issue advance', 'FINANCE', a.stage, 1, 'pay', a.requested_at
    from public.expense_advance a
    where a.status = 'Approved' and public.expense_has_role('FINANCE') and a.employee_code <> public.expense_my_code()
  ) x
$$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Super Admin: approval teams
-- ---------------------------------------------------------------------------------------------------
-- The HR, HR Head and Accounts teams, with names.
create or replace function public.expense_admin_team() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.expense_is_admin() then raise exception 'Only the Super Admin can see the approval teams.'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object('role', m.role, 'employeeCode', m.employee_code, 'name', public.expense_name_of(m.employee_code))
                              order by m.role, m.employee_code), '[]'::jsonb)
    from public.expense_role_member m where m.role in ('HR','HR_HEAD','ACCOUNTS')
  );
end $$;

-- Saves all three teams at once. p: {"HR": ["D10586", ...], "HR_HEAD": [...], "ACCOUNTS": [...]}
-- Each person needs a portal login (a profile with that employee code).
create or replace function public.expense_admin_save_team(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_role text;
  v_codes text[];
  v_missing text;
begin
  if not public.expense_is_admin() then raise exception 'Only the Super Admin can change the approval teams.'; end if;

  foreach v_role in array array['HR','HR_HEAD','ACCOUNTS'] loop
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

-- ---------------------------------------------------------------------------------------------------
-- 6. Super Admin: every submitted claim and who it is waiting with
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_admin_claims() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.expense_is_admin() then raise exception 'Only the Super Admin can see every claim.'; end if;
  return (
    select coalesce(jsonb_agg(x order by x.submitted_at desc), '[]'::jsonb) from (
      select c.id, c.number, c.employee_code, c.employee_name, c.grade, c.card, c.purpose, c.total, c.result, c.late,
             c.status, c.stage, c.cycle, c.submitted_at, c.updated_at,
             st.label as step_label, st.step_role,
             case when c.status = 'Pending' then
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
-- 7. Access: the new functions. expense_name_of stays internal.
-- ---------------------------------------------------------------------------------------------------
revoke execute on function public.expense_name_of(text) from public, anon, authenticated;
revoke execute on function public.expense_admin_team() from public, anon;
revoke execute on function public.expense_admin_save_team(jsonb) from public, anon;
revoke execute on function public.expense_admin_claims() from public, anon;
grant execute on function public.expense_admin_team() to authenticated;
grant execute on function public.expense_admin_save_team(jsonb) to authenticated;
grant execute on function public.expense_admin_claims() to authenticated;
-- create or replace keeps the grants of the functions that already existed.

-- Check after running:
--   select role, employee_code, note from public.expense_role_member where role in ('HR','HR_HEAD','ACCOUNTS') order by 1, 2;
