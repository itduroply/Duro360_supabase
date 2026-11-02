-- Expense: monthly fuel claim (Local Conveyance) and the HR "Policy and setup" module.
--
-- What this adds:
--   1. expense_policy        policy values (limits, fuel, lodging, boarding, DA, own stay), saved as versions.
--                            A claim uses the latest version. Older versions stay for the record.
--   2. expense_petrol_rate   petrol price per litre. A city row (city filled) or a state row (city empty).
--                            Loaded with the 44 city rates of Petrol_rate_pan_india.xlsx as on 16 Oct 2026.
--                            These are indicative compiled rates: HR must check them against local pumps.
--   3. expense_vehicle       each employee's own vehicle (2W / 4W), registration number, driving licence
--                            and ownership proof checks, and an optional state whose petrol rate applies.
--   4. expense_get_profile   now also returns department, designation, branch, vehicle and policyAdmin.
--   5. expense_submit_claim  a monthly fuel claim gets an FU- number (other claims keep OS- / LC-).
--
-- Who can change these: the Super Admin, the Expense admin, and anyone in the HR or HR Head team.
-- Everyone signed in can read the policy and the petrol rates (the claim form needs them).
--
-- Run this whole file in the Supabase SQL editor AFTER 20261215120000_expense_accounts_levels.sql.
-- Nothing here deletes or changes a claim.

begin;

-- ---------------------------------------------------------------------------------------------------
-- 1. Who may change policy and setup
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_is_policy_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select public.expense_is_admin() or public.expense_has_role('HR') or public.expense_has_role('HR_HEAD')
$$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------------------------------
create table if not exists public.expense_policy (
  version integer primary key,
  effective_from date not null,
  params jsonb not null,
  note text,
  updated_by_code text,
  updated_by_name text,
  created_at timestamptz not null default now()
);

create table if not exists public.expense_petrol_rate (
  id uuid primary key default gen_random_uuid(),
  city text,                       -- empty = a state rate set by HR
  state text not null,
  rate numeric(8,2) not null check (rate > 0 and rate < 1000),
  rate_date date not null,
  source text,
  updated_by_code text,
  updated_at timestamptz not null default now()
);
create unique index if not exists expense_petrol_rate_place_uq
  on public.expense_petrol_rate (lower(btrim(state)), lower(btrim(coalesce(city, ''))));

create table if not exists public.expense_vehicle (
  employee_code text primary key,
  vehicle_type text not null check (vehicle_type in ('2W','4W')),
  reg_no text,
  dl_valid boolean not null default false,
  ownership_proof boolean not null default false,
  rate_state text,                 -- optional: use this state's petrol rate instead of the city rate
  updated_by_code text,
  updated_at timestamptz not null default now()
);

alter table public.expense_policy enable row level security;
alter table public.expense_petrol_rate enable row level security;
alter table public.expense_vehicle enable row level security;

drop policy if exists expense_policy_select on public.expense_policy;
create policy expense_policy_select on public.expense_policy for select to authenticated using (true);
drop policy if exists expense_petrol_rate_select on public.expense_petrol_rate;
create policy expense_petrol_rate_select on public.expense_petrol_rate for select to authenticated using (true);
drop policy if exists expense_vehicle_select on public.expense_vehicle;
create policy expense_vehicle_select on public.expense_vehicle for select to authenticated
  using (employee_code = public.expense_my_code() or public.expense_is_policy_admin() or public.expense_is_reviewer());

grant select on public.expense_policy, public.expense_petrol_rate, public.expense_vehicle to authenticated;

-- ---------------------------------------------------------------------------------------------------
-- 3. Version 1 of the policy: Domestic Travel Policy DIL/HRP/017-3 (same values as src/utils/expensePolicy.js)
-- ---------------------------------------------------------------------------------------------------
insert into public.expense_policy (version, effective_from, params, note, updated_by_name)
values (1, date '2026-06-01', $json${
  "limits": {"variancePct": 10, "maxStayDays": 10, "submitWindowHours": 72, "sameDayHours": 8},
  "fuel": {"litresPerDay2W": 2, "litresPerDay4W": 5, "nsmExceptionLitres4W": 4, "beyondKmPerDay2W": 60,
           "ratePerKmBeyond2W": 4, "maintenanceCap2W": 1000, "maintenanceCap4W": 2000},
  "lodging": {
    "M8": null,
    "M7": {"A": 8000, "B": 6500, "C": 5000, "D": 4500},
    "M6": {"A": 8000, "B": 6500, "C": 5000, "D": 4500},
    "M5": {"A": 7000, "B": 6000, "C": 5000, "D": 4500},
    "M4": {"A": 6000, "B": 5000, "C": 4500, "D": 4000},
    "M3": {"A": 4250, "B": 4000, "C": 3750, "D": 3250},
    "M2": {"A": 3000, "B": 3000, "C": 2500, "D": 2000},
    "M1": {"A": 2500, "B": 2000, "C": 1750, "D": 1500},
    "M0": {"A": 2500, "B": 2000, "C": 1750, "D": 1500}},
  "boarding": {
    "M8": null,
    "M7": {"A": 1870, "B": 1650, "C": 1375, "D": 1100},
    "M6": {"A": 1870, "B": 1650, "C": 1375, "D": 1100},
    "M5": {"A": 1375, "B": 1375, "C": 1100, "D": 825},
    "M4": {"A": 990, "B": 880, "C": 825, "D": 550},
    "M3": {"A": 880, "B": 770, "C": 660, "D": 495},
    "M2": {"A": 770, "B": 660, "C": 550, "D": 440},
    "M1": {"A": 660, "B": 550, "C": 440, "D": 385},
    "M0": {"A": 660, "B": 550, "C": 440, "D": 385}},
  "da": {"M8": 2000, "M7": 1500, "M6": 1000, "M5": 600, "M4": 500, "M3": 400, "M2": 300, "M1": 200, "M0": 200},
  "ownStay": {"M8": 4000, "M7": 3000, "M6": 2500, "M5": 2000, "M4": 1500, "M3": 1200, "M2": 1000, "M1": 600, "M0": 600}
}$json$::jsonb, 'Domestic Travel Policy DIL/HRP/017-3, effective 01.06.2026', 'System')
on conflict (version) do nothing;

-- ---------------------------------------------------------------------------------------------------
-- 4. Petrol rates as on 16 Oct 2026 (Petrol_rate_pan_india.xlsx, indicative compiled rates)
-- ---------------------------------------------------------------------------------------------------
insert into public.expense_petrol_rate (city, state, rate, rate_date, source)
select v.city, v.state, v.rate, v.rate_date, 'Petrol_rate_pan_india.xlsx'
from (values
  ('Agra', 'Uttar Pradesh', 101.67, date '2026-10-16'),
  ('Ahmedabad', 'Gujarat', 101.83, date '2026-10-16'),
  ('Allahabad / Prayagraj', 'Uttar Pradesh', 102.49, date '2026-10-16'),
  ('Bangalore / Bengaluru', 'Karnataka', 111.68, date '2026-10-16'),
  ('Bhopal', 'Madhya Pradesh', 113.51, date '2026-10-16'),
  ('Bhubaneswar', 'Odisha', 108.97, date '2026-10-16'),
  ('Chandigarh', 'Chandigarh', 101.54, date '2026-10-16'),
  ('Chennai', 'Tamil Nadu', 107.76, date '2026-10-16'),
  ('Coimbatore', 'Tamil Nadu', 108.82, date '2026-10-16'),
  ('Dehradun', 'Uttarakhand', 101.99, date '2026-10-16'),
  ('Delhi', 'Delhi', 102.12, date '2026-10-16'),
  ('Faridabad', 'Haryana', 103.29, date '2026-10-16'),
  ('Ghaziabad', 'Uttar Pradesh', 102.04, date '2026-10-16'),
  ('Gurugram / Gurgaon', 'Haryana', 102.97, date '2026-10-16'),
  ('Hyderabad', 'Telangana', 116.15, date '2026-10-16'),
  ('Jaipur', 'Rajasthan', 113.19, date '2026-10-16'),
  ('Kolkata', 'West Bengal', 113.51, date '2026-10-16'),
  ('Lucknow', 'Uttar Pradesh', 101.86, date '2026-10-16'),
  ('Mumbai', 'Maharashtra', 111.21, date '2026-10-16'),
  ('Noida', 'Uttar Pradesh', 101.96, date '2026-10-16'),
  ('Patna', 'Bihar', 113.37, date '2026-10-16'),
  ('Pune', 'Maharashtra', 111.9, date '2026-10-16'),
  ('Raipur', 'Chhattisgarh', 106.88, date '2026-10-16'),
  ('Rajkot', 'Gujarat', 102.19, date '2026-10-16'),
  ('Ranchi', 'Jharkhand', 105.2, date '2026-10-16'),
  ('Shimla', 'Himachal Pradesh', 102.55, date '2026-10-16'),
  ('Srinagar', 'Jammu & Kashmir', 107.66, date '2026-10-16'),
  ('Surat', 'Gujarat', 101.96, date '2026-10-16'),
  ('Thane', 'Maharashtra', 111.09, date '2026-10-16'),
  ('Trivandrum / Thiruvananthapuram', 'Kerala', 114.67, date '2026-10-16'),
  ('Vadodara', 'Gujarat', 101.49, date '2026-10-16'),
  ('Varanasi', 'Uttar Pradesh', 102.96, date '2026-10-16'),
  ('Visakhapatnam', 'Andhra Pradesh', 115.69, date '2026-10-16'),
  ('Puducherry', 'Puducherry', 103.32, date '2026-10-16'),
  ('Mysuru', 'Karnataka', 111.68, date '2026-10-16'),
  ('Mangaluru', 'Karnataka', 111.68, date '2026-10-16'),
  ('Ajmer', 'Rajasthan', 112.31, date '2026-10-16'),
  ('Aligarh', 'Uttar Pradesh', 102.29, date '2026-10-16'),
  ('Patiala', 'Punjab', 105.56, date '2026-10-16'),
  ('Jammu', 'Jammu & Kashmir', 107.66, date '2026-10-16'),
  ('Aurangabad / Chhatrapati Sambhajinagar', 'Maharashtra', 114.28, date '2026-10-16'),
  ('Erode', 'Tamil Nadu', 109.03, date '2026-10-16'),
  ('Salem', 'Tamil Nadu', 109.48, date '2026-10-16'),
  ('Tiruchirappalli', 'Tamil Nadu', 108.6, date '2026-10-16')
) as v(city, state, rate, rate_date)
where not exists (select 1 from public.expense_petrol_rate);

-- ---------------------------------------------------------------------------------------------------
-- 5. Policy: save a new version
-- ---------------------------------------------------------------------------------------------------
create or replace function public.expense_policy_save(p_params jsonb, p_effective date, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_next integer;
  v_row public.expense_policy;
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can change the policy.'; end if;
  if p_params is null or jsonb_typeof(p_params) <> 'object' then raise exception 'Policy values are missing.'; end if;
  if not (p_params ? 'limits' and p_params ? 'fuel' and p_params ? 'lodging' and p_params ? 'boarding' and p_params ? 'da' and p_params ? 'ownStay') then
    raise exception 'Policy values are incomplete.';
  end if;
  if p_effective is null then raise exception 'Choose the date the new version takes effect.'; end if;

  select coalesce(max(version), 0) + 1 into v_next from public.expense_policy;
  insert into public.expense_policy (version, effective_from, params, note, updated_by_code, updated_by_name)
  values (v_next, p_effective, p_params, nullif(btrim(coalesce(p_note, '')), ''), public.expense_my_code(),
          (select name from public.profiles where id = auth.uid()))
  returning * into v_row;
  perform public.expense_log('Policy changed', 'policy', null, 'v' || v_next, coalesce(p_note, ''));
  return to_jsonb(v_row);
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 6. Petrol rates: save one row, delete one row, import a list
-- ---------------------------------------------------------------------------------------------------
-- p: {"id"?, "city"?, "state", "rate", "rateDate"}
create or replace function public.expense_petrol_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := nullif(p->>'id', '')::uuid;
  v_city text := nullif(btrim(coalesce(p->>'city', '')), '');
  v_state text := nullif(btrim(coalesce(p->>'state', '')), '');
  v_rate numeric := nullif(p->>'rate', '')::numeric;
  v_date date := coalesce(nullif(p->>'rateDate', '')::date, (now() at time zone 'Asia/Kolkata')::date);
  v_row public.expense_petrol_rate;
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can change petrol rates.'; end if;
  if v_state is null then raise exception 'Choose the state.'; end if;
  if v_rate is null or v_rate <= 0 or v_rate >= 1000 then raise exception 'Enter a rate between Rs 1 and Rs 999 a litre.'; end if;
  if v_date > (now() at time zone 'Asia/Kolkata')::date then raise exception 'The rate date cannot be in the future.'; end if;

  if v_id is not null then
    update public.expense_petrol_rate set city = v_city, state = v_state, rate = v_rate, rate_date = v_date,
      source = 'Entered by HR', updated_by_code = public.expense_my_code(), updated_at = now()
    where id = v_id returning * into v_row;
    if not found then raise exception 'Rate not found.'; end if;
  else
    insert into public.expense_petrol_rate (city, state, rate, rate_date, source, updated_by_code)
    values (v_city, v_state, v_rate, v_date, 'Entered by HR', public.expense_my_code())
    on conflict (lower(btrim(state)), lower(btrim(coalesce(city, ''))))
    do update set rate = excluded.rate, rate_date = excluded.rate_date, source = excluded.source,
                  updated_by_code = excluded.updated_by_code, updated_at = now()
    returning * into v_row;
  end if;
  perform public.expense_log('Petrol rate saved', 'policy', null, coalesce(v_city, v_state), 'Rs ' || v_rate || ' a litre, as on ' || v_date);
  return to_jsonb(v_row);
end $$;

create or replace function public.expense_petrol_delete(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_row public.expense_petrol_rate;
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can change petrol rates.'; end if;
  delete from public.expense_petrol_rate where id = p_id returning * into v_row;
  if not found then raise exception 'Rate not found.'; end if;
  perform public.expense_log('Petrol rate removed', 'policy', null, coalesce(v_row.city, v_row.state), null);
end $$;

-- p_rows: [{"city", "state", "rate", "rateDate"}]. Replaces every city row; state rows set by HR stay.
create or replace function public.expense_petrol_import(p_rows jsonb, p_source text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r jsonb;
  v_n integer := 0;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can import petrol rates.'; end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'The file has no petrol rates. It needs City, State and Rate columns.';
  end if;
  for r in select * from jsonb_array_elements(p_rows) loop
    if nullif(btrim(coalesce(r->>'city', '')), '') is null or nullif(btrim(coalesce(r->>'state', '')), '') is null then
      raise exception 'Every row needs a city and a state.';
    end if;
    if coalesce(nullif(r->>'rate', '')::numeric, 0) <= 0 or (r->>'rate')::numeric >= 1000 then
      raise exception 'Rate for % is not valid.', r->>'city';
    end if;
    if coalesce(nullif(r->>'rateDate', '')::date, v_today) > v_today then
      raise exception 'Rate date for % is in the future.', r->>'city';
    end if;
  end loop;

  delete from public.expense_petrol_rate where city is not null;
  insert into public.expense_petrol_rate (city, state, rate, rate_date, source, updated_by_code)
  select distinct on (lower(btrim(x->>'state')), lower(btrim(x->>'city')))
         btrim(x->>'city'), btrim(x->>'state'), (x->>'rate')::numeric,
         coalesce(nullif(x->>'rateDate', '')::date, v_today), coalesce(nullif(p_source, ''), 'Imported file'), public.expense_my_code()
  from jsonb_array_elements(p_rows) x;
  get diagnostics v_n = row_count;
  perform public.expense_log('Petrol rates imported', 'policy', null, coalesce(p_source, 'file'), v_n || ' cities');
  return jsonb_build_object('rows', v_n);
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 7. Employees and vehicles
-- ---------------------------------------------------------------------------------------------------
-- Every active employee with grade, department and vehicle, for the Employees tab.
create or replace function public.expense_policy_employees() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can see this list.'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'employeeCode', upper(btrim(h.employee_id)), 'name', h.full_name, 'designation', h.designation,
      'department', h.department, 'grade', public.expense_grade_of(upper(btrim(h.employee_id))), 'rawGrade', h.grade,
      'branch', h.branch, 'subBranch', h.sub_branch, 'reportsTo', upper(nullif(btrim(h.reporting_manager), '')),
      'vehicle', case when v.employee_code is null then null else jsonb_build_object(
        'type', v.vehicle_type, 'regNo', v.reg_no, 'dlValid', v.dl_valid, 'ownershipProof', v.ownership_proof, 'rateState', v.rate_state) end
    ) order by h.full_name), '[]'::jsonb)
    from public.hr_users h
    left join public.expense_vehicle v on v.employee_code = upper(btrim(h.employee_id))
    where h.leaving_date is null and nullif(btrim(h.employee_id), '') is not null
  );
end $$;

-- p: {"employeeCode", "vehicle": null | {"type", "regNo", "dlValid", "ownershipProof", "rateState"}}
create or replace function public.expense_vehicle_save(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_code text := upper(btrim(coalesce(p->>'employeeCode', '')));
  v jsonb := p->'vehicle';
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can change vehicle details.'; end if;
  if v_code = '' then raise exception 'Employee code is missing.'; end if;
  if v is null or jsonb_typeof(v) = 'null' then
    delete from public.expense_vehicle where employee_code = v_code;
    perform public.expense_log('Vehicle removed', 'policy', null, v_code, null);
    return;
  end if;
  if (v->>'type') not in ('2W','4W') then raise exception 'Choose two-wheeler or four-wheeler.'; end if;
  insert into public.expense_vehicle (employee_code, vehicle_type, reg_no, dl_valid, ownership_proof, rate_state, updated_by_code, updated_at)
  values (v_code, v->>'type', nullif(upper(btrim(coalesce(v->>'regNo', ''))), ''), coalesce((v->>'dlValid')::boolean, false),
          coalesce((v->>'ownershipProof')::boolean, false), nullif(btrim(coalesce(v->>'rateState', '')), ''), public.expense_my_code(), now())
  on conflict (employee_code) do update set vehicle_type = excluded.vehicle_type, reg_no = excluded.reg_no, dl_valid = excluded.dl_valid,
    ownership_proof = excluded.ownership_proof, rate_state = excluded.rate_state, updated_by_code = excluded.updated_by_code, updated_at = now();
  perform public.expense_log('Vehicle saved', 'policy', null, v_code, v->>'type');
end $$;

-- Who holds each Expense role, for the Approval routing tab.
create or replace function public.expense_policy_role_holders() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.expense_is_policy_admin() then raise exception 'Only HR or the administrator can see this list.'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object('role', m.role, 'employeeCode', m.employee_code, 'name', public.expense_name_of(m.employee_code))
                              order by m.role, m.employee_code), '[]'::jsonb)
    from public.expense_role_member m
  );
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 8. Profile: add department, designation, branch, vehicle and policyAdmin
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
    'department', (select h.department from public.hr_users h where upper(btrim(h.employee_id)) = public.expense_my_code() limit 1),
    'designation', (select h.designation from public.hr_users h where upper(btrim(h.employee_id)) = public.expense_my_code() limit 1),
    'managerCode', public.expense_manager_of(p.employee_id),
    'managerName', (select h.full_name from public.hr_users h where upper(btrim(h.employee_id)) = public.expense_manager_of(p.employee_id) limit 1),
    'roles', coalesce((select jsonb_agg(m.role) from public.expense_role_member m where m.employee_code = public.expense_my_code()), '[]'::jsonb),
    'vehicle', (select jsonb_build_object('type', v.vehicle_type, 'regNo', v.reg_no, 'dlValid', v.dl_valid,
                                          'ownershipProof', v.ownership_proof, 'rateState', v.rate_state)
                from public.expense_vehicle v where v.employee_code = public.expense_my_code()),
    'isAdmin', public.expense_is_admin(),
    'policyAdmin', public.expense_is_policy_admin(),
    'hasReports', exists (select 1 from public.hr_users h where upper(nullif(btrim(h.reporting_manager), '')) = public.expense_my_code())
  )
  from public.profiles p where p.id = auth.uid()
$$;

-- ---------------------------------------------------------------------------------------------------
-- 9. Submit: a monthly fuel claim is numbered FU-YYMM-nnnn (same rules as before otherwise)
-- ---------------------------------------------------------------------------------------------------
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
  v_prefix := case when v_row.card = 'outstation' then 'OS'
                   when v_row.payload->>'kind' = 'fuel' then 'FU'
                   else 'LC' end;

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

-- ---------------------------------------------------------------------------------------------------
-- 10. Grants
-- ---------------------------------------------------------------------------------------------------
revoke execute on function public.expense_is_policy_admin() from public, anon;
grant execute on function public.expense_is_policy_admin() to authenticated;
grant execute on function public.expense_policy_save(jsonb, date, text) to authenticated;
grant execute on function public.expense_petrol_save(jsonb) to authenticated;
grant execute on function public.expense_petrol_delete(uuid) to authenticated;
grant execute on function public.expense_petrol_import(jsonb, text) to authenticated;
grant execute on function public.expense_policy_employees() to authenticated;
grant execute on function public.expense_vehicle_save(jsonb) to authenticated;
grant execute on function public.expense_policy_role_holders() to authenticated;
grant execute on function public.expense_get_profile() to authenticated;
grant execute on function public.expense_submit_claim(uuid, text, numeric) to authenticated;
revoke execute on function public.expense_policy_save(jsonb, date, text), public.expense_petrol_save(jsonb),
  public.expense_petrol_delete(uuid), public.expense_petrol_import(jsonb, text), public.expense_policy_employees(),
  public.expense_vehicle_save(jsonb), public.expense_policy_role_holders() from public, anon;

commit;
