-- Complaint approvals.
--
-- A complaint is approved in two steps before it is accepted:
--   1. A manager in the filer's reporting line. Which manager depends on the
--      amount: complaint_approval_band maps an amount range to a level, where
--      level 1 is the filer's own reporting manager, level 2 that manager's
--      manager, and so on. The line is walked by employee code through
--      profiles.employee_id -> profiles.reporting_manager.
--   2. The accounts team: any one active member of complaint_accounts_member.
--
-- A rejection at either step needs a reason, which the filer sees. Nothing
-- moves until the current approver acts. Bands and the accounts team are
-- edited from the portal (Complaints -> Approval settings), never in code.
--
-- A band is read when the complaint is filed. Changing a band later changes
-- new complaints only. If the reporting line is shorter than the band asks
-- for, the highest manager that exists gets it. If there is no manager at
-- all, or no band matches the amount, the complaint goes straight to the
-- accounts team.
--
-- Decisions are written by complaint_decide(), called by the
-- complaint-approvals Edge Function (which also sends the mails). Browsers
-- only read.

-- ── Statuses and routing columns ─────────────────────────────────────
alter table public.complaints drop constraint if exists complaints_status_check;
alter table public.complaints
  add constraint complaints_status_check
  check (status in ('REGISTERED', 'IN_REVIEW', 'RESOLVED', 'REJECTED', 'PENDING_MANAGER', 'PENDING_ACCOUNTS', 'APPROVED'));

alter table public.complaints
  add column if not exists current_approver_id uuid references public.profiles (id) on delete set null,
  add column if not exists current_approver_name text,
  -- The level the band asked for, and the level actually found in the line.
  add column if not exists requested_level integer,
  add column if not exists manager_level integer,
  add column if not exists rejection_reason text,
  add column if not exists approved_at timestamptz;

create index if not exists idx_complaints_current_approver on public.complaints (current_approver_id) where current_approver_id is not null;
create index if not exists idx_complaints_status on public.complaints (status);

-- ── Settings: amount bands and the accounts team ──────────────────────
create table if not exists public.complaint_approval_band (
  id serial primary key,
  min_amount numeric(14, 2) not null check (min_amount >= 0),
  -- null = no upper limit
  max_amount numeric(14, 2) check (max_amount is null or max_amount >= min_amount),
  manager_level integer not null check (manager_level >= 1 and manager_level <= 10),
  is_active boolean not null default true,
  updated_at timestamptz not null default now()
);

insert into public.complaint_approval_band (min_amount, max_amount, manager_level)
select * from (values
  (0::numeric, 10000::numeric, 1),
  (10000.01::numeric, 25000::numeric, 2),
  (25000.01::numeric, 50000::numeric, 3),
  (50000.01::numeric, null::numeric, 4)
) as seed (min_amount, max_amount, manager_level)
where not exists (select 1 from public.complaint_approval_band);

create table if not exists public.complaint_accounts_member (
  profile_id uuid primary key references public.profiles (id) on delete cascade,
  added_at timestamptz not null default now()
);

-- ── Audit: every decision ─────────────────────────────────────────────
create table if not exists public.complaint_approval (
  id uuid primary key default gen_random_uuid(),
  complaint_id uuid not null references public.complaints (id) on delete cascade,
  stage text not null check (stage in ('MANAGER', 'ACCOUNTS')),
  manager_level integer,
  approver_id uuid references public.profiles (id) on delete set null,
  approver_name text,
  decision text not null check (decision in ('APPROVED', 'REJECTED')),
  reason text,
  decided_at timestamptz not null default now()
);
create index if not exists idx_complaint_approval_complaint on public.complaint_approval (complaint_id, decided_at);
create index if not exists idx_complaint_approval_approver on public.complaint_approval (approver_id, decided_at desc);

-- ── Helpers used by policies ──────────────────────────────────────────
create or replace function public.is_complaint_accounts_member()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.complaint_accounts_member m
    join public.profiles p on p.id = m.profile_id
    where m.profile_id = auth.uid() and p.status = 'ACTIVE'
  )
$$;

create or replace function public.complaint_acted_by_me(p_complaint uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.complaint_approval a where a.complaint_id = p_complaint and a.approver_id = auth.uid())
$$;

-- May the signed-in person read this complaint: a complaints user, the
-- filer, the manager it waits on, the accounts team while it waits on
-- them, or anyone who decided it earlier.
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
      or (p_status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
      or public.complaint_acted_by_me(p_id)
$$;

-- Same test for a file in the complaint-docs bucket, whose name starts with
-- the complaint id.
create or replace function public.can_see_complaint_folder(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  folder text := split_part(p_name, '/', 1);
  c record;
begin
  if folder !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return false;
  end if;
  select id, filed_by, current_approver_id, status into c from public.complaints where id = folder::uuid;
  if not found then return false; end if;
  return public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status);
end;
$$;

revoke all on function public.is_complaint_accounts_member() from public;
revoke all on function public.complaint_acted_by_me(uuid) from public;
revoke all on function public.can_see_complaint(uuid, uuid, uuid, text) from public;
revoke all on function public.can_see_complaint_folder(text) from public;
grant execute on function public.is_complaint_accounts_member() to authenticated;
grant execute on function public.complaint_acted_by_me(uuid) to authenticated;
grant execute on function public.can_see_complaint(uuid, uuid, uuid, text) to authenticated;
grant execute on function public.can_see_complaint_folder(text) to authenticated;

-- ── Row access ────────────────────────────────────────────────────────
drop policy if exists "complaints_select" on public.complaints;
create policy "complaints_select"
  on public.complaints for select
  to authenticated
  using (public.can_see_complaint(id, filed_by, current_approver_id, status));

drop policy if exists "complaint_docs_select" on storage.objects;
create policy "complaint_docs_select"
  on storage.objects for select
  to authenticated
  using (bucket_id = 'complaint-docs' and (public.can_manage_complaints() or public.can_see_complaint_folder(name)));

alter table public.complaint_approval enable row level security;
create policy "complaint_approval_select"
  on public.complaint_approval for select
  to authenticated
  using (
    approver_id = auth.uid()
    or public.can_manage_complaints()
    or exists (select 1 from public.complaints c where c.id = complaint_id and c.filed_by = auth.uid())
  );
grant select on public.complaint_approval to authenticated;

alter table public.complaint_approval_band enable row level security;
create policy "complaint_approval_band_select" on public.complaint_approval_band for select to authenticated using (true);
grant select on public.complaint_approval_band to authenticated;

alter table public.complaint_accounts_member enable row level security;
create policy "complaint_accounts_member_select" on public.complaint_accounts_member for select to authenticated using (true);
grant select on public.complaint_accounts_member to authenticated;

-- ── Routing ───────────────────────────────────────────────────────────
-- The manager who should approve a complaint of this amount for this filer.
-- No row when there is no manager to send it to.
create or replace function public.complaint_route(p_filer uuid, p_amount numeric)
returns table (approver_id uuid, approver_name text, manager_level integer, requested_level integer)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  wanted integer;
  current_code text;
  next_code text;
  seen text[] := '{}';
  step integer := 0;
  found_id uuid;
  found_name text;
  found_level integer;
  person record;
begin
  -- The band for this amount. With overlapping bands the one that starts
  -- highest wins.
  select b.manager_level into wanted
  from public.complaint_approval_band b
  where b.is_active and p_amount >= b.min_amount and (b.max_amount is null or p_amount <= b.max_amount)
  order by b.min_amount desc, b.manager_level desc
  limit 1;
  if wanted is null then return; end if;

  select upper(trim(employee_id)) into current_code from public.profiles where id = p_filer;
  if current_code is null or current_code = '' then return; end if;

  -- Walk up the reporting line one manager at a time. A manager who has no
  -- active login is passed over, but the walk continues through them.
  while step < wanted loop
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
  return query select found_id, found_name, found_level, wanted;
end;
$$;
revoke all on function public.complaint_route(uuid, numeric) from public, anon, authenticated;

-- Set at filing. file_complaint() inserts with the default status, so this
-- trigger decides where the complaint goes without changing that function.
create or replace function public.complaint_set_route()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r_approver_id uuid;
  r_approver_name text;
  r_manager_level integer;
  r_requested_level integer;
  wanted integer;
begin
  if new.status <> 'REGISTERED' then return new; end if;
  -- Scalars, not a record: with no manager the route returns no row, and
  -- scalars are then simply null.
  select approver_id, approver_name, manager_level, requested_level
    into r_approver_id, r_approver_name, r_manager_level, r_requested_level
  from public.complaint_route(new.filed_by, new.amount);
  if r_approver_id is not null then
    new.status := 'PENDING_MANAGER';
    new.current_approver_id := r_approver_id;
    new.current_approver_name := r_approver_name;
    new.manager_level := r_manager_level;
    new.requested_level := r_requested_level;
  else
    select b.manager_level into wanted
    from public.complaint_approval_band b
    where b.is_active and new.amount >= b.min_amount and (b.max_amount is null or new.amount <= b.max_amount)
    order by b.min_amount desc limit 1;
    new.status := 'PENDING_ACCOUNTS';
    new.current_approver_id := null;
    new.current_approver_name := 'Accounts team';
    new.requested_level := wanted;
  end if;
  return new;
end;
$$;

drop trigger if exists complaints_route on public.complaints;
create trigger complaints_route
  before insert on public.complaints
  for each row execute function public.complaint_set_route();

-- ── Decisions ─────────────────────────────────────────────────────────
-- Called with the service role by the complaint-approvals Edge Function,
-- which passes the signed-in person as p_actor. Returns what the function
-- needs to send the mails.
create or replace function public.complaint_decide(p_actor uuid, p_complaint uuid, p_decision text, p_reason text)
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
revoke all on function public.complaint_decide(uuid, uuid, text, text) from public, anon, authenticated;

-- ── What the signed-in person sees ────────────────────────────────────
-- Access flags for the Complaints page and the sidebar.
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
    'pending', (
      select count(*) from public.complaints c
      where (c.status = 'PENDING_MANAGER' and c.current_approver_id = auth.uid())
         or (c.status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
    ),
    'hasHistory', exists (select 1 from public.complaint_approval a where a.approver_id = auth.uid())
  )
$$;

-- Complaints waiting on the signed-in person, newest first.
create or replace function public.my_complaint_approvals()
returns setof public.complaints
language sql
stable
security definer
set search_path = public
as $$
  select c.* from public.complaints c
  where (c.status = 'PENDING_MANAGER' and c.current_approver_id = auth.uid())
     or (c.status = 'PENDING_ACCOUNTS' and public.is_complaint_accounts_member())
  order by c.created_at desc
$$;

-- Every decision the signed-in person made, with the complaint beside it.
create or replace function public.my_complaint_history()
returns table (
  id uuid, complaint_id uuid, stage text, manager_level integer, decision text, reason text, decided_at timestamptz,
  complaint_no text, dealer_name text, dealer_code text, amount numeric, filed_by_name text, status text, created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select a.id, a.complaint_id, a.stage, a.manager_level, a.decision, a.reason, a.decided_at,
         c.complaint_no, c.dealer_name, c.dealer_code, c.amount, c.filed_by_name, c.status, c.created_at
  from public.complaint_approval a
  join public.complaints c on c.id = a.complaint_id
  where a.approver_id = auth.uid()
  order by a.decided_at desc
$$;

revoke all on function public.my_complaint_access() from public;
revoke all on function public.my_complaint_approvals() from public;
revoke all on function public.my_complaint_history() from public;
grant execute on function public.my_complaint_access() to authenticated;
grant execute on function public.my_complaint_approvals() to authenticated;
grant execute on function public.my_complaint_history() to authenticated;
