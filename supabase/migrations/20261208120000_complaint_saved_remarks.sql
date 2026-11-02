-- Saved remarks: the person who holds a complaint can save their remark without deciding.
-- The filer and everyone who can read the complaint then see who saved it and when.
--
--   complaint_saved_remark          one row per complaint and stage (COORDINATOR, MANAGER, LEVEL, FACTORY, ACCOUNTS)
--   complaint_save_remark(p_complaint, p_remarks)  saves or replaces the remark of the stage the complaint is in.
--                                    An empty remark removes it. Returns the saved row.
--
-- Who may save: the same people who may decide at that stage (Coordinator, the manager the complaint
-- waits on, the factory team, the accounts team) and a Super Admin.
-- When the stage is decided, the saved remark is deleted. The decision keeps the final reason.
-- complaint_decide() is not changed.

create table if not exists public.complaint_saved_remark (
  id uuid primary key default gen_random_uuid(),
  complaint_id uuid not null references public.complaints (id) on delete cascade,
  stage text not null check (stage in ('COORDINATOR', 'MANAGER', 'LEVEL', 'FACTORY', 'ACCOUNTS')),
  manager_level integer,
  remarks text not null check (length(btrim(remarks)) > 0 and length(remarks) <= 2000),
  author_id uuid references public.profiles (id) on delete set null,
  author_name text,
  saved_at timestamptz not null default now(),
  unique (complaint_id, stage)
);

alter table public.complaint_saved_remark enable row level security;

-- Readable by everyone who can read the complaint (the filer included). Written only by the function below.
drop policy if exists "complaint_saved_remark_select" on public.complaint_saved_remark;
create policy "complaint_saved_remark_select"
  on public.complaint_saved_remark for select
  to authenticated
  using (
    public.can_manage_complaints()
    or exists (
      select 1 from public.complaints c
      where c.id = complaint_id
        and public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status)
    )
  );
grant select on public.complaint_saved_remark to authenticated;

create or replace function public.complaint_save_remark(p_complaint uuid, p_remarks text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  v_text text := nullif(btrim(coalesce(p_remarks, '')), '');
  v_stage text;
  v_name text;
  v_allowed boolean;
  r public.complaint_saved_remark%rowtype;
begin
  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;

  v_stage := case c.status
    when 'PENDING_COORDINATOR' then 'COORDINATOR'
    when 'PENDING_MANAGER' then 'MANAGER'
    when 'PENDING_LEVEL' then 'LEVEL'
    when 'PENDING_FACTORY' then 'FACTORY'
    when 'PENDING_ACCOUNTS' then 'ACCOUNTS'
    else null
  end;
  if v_stage is null then raise exception 'This complaint is not waiting for a decision.'; end if;

  v_allowed := public.vc_is_superadmin() or case v_stage
    when 'COORDINATOR' then public.is_complaint_coordinator()
    when 'MANAGER' then c.current_approver_id = auth.uid()
    when 'LEVEL' then c.current_approver_id = auth.uid()
    when 'FACTORY' then public.is_complaint_factory_member()
    when 'ACCOUNTS' then public.is_complaint_accounts_member()
  end;
  if not coalesce(v_allowed, false) then raise exception 'You cannot save a remark on this complaint.'; end if;

  if v_text is null then
    delete from public.complaint_saved_remark where complaint_id = p_complaint and stage = v_stage;
    return null;
  end if;
  if length(v_text) > 2000 then raise exception 'A remark can be up to 2000 characters.'; end if;

  select name into v_name from public.profiles where id = auth.uid();
  insert into public.complaint_saved_remark (complaint_id, stage, manager_level, remarks, author_id, author_name, saved_at)
  values (p_complaint, v_stage, case when v_stage in ('MANAGER', 'LEVEL') then c.manager_level end, v_text, auth.uid(), v_name, now())
  on conflict (complaint_id, stage) do update
    set remarks = excluded.remarks, manager_level = excluded.manager_level,
        author_id = excluded.author_id, author_name = excluded.author_name, saved_at = excluded.saved_at
  returning * into r;
  return to_jsonb(r);
end;
$$;
revoke all on function public.complaint_save_remark(uuid, text) from public, anon;
grant execute on function public.complaint_save_remark(uuid, text) to authenticated;

-- A decision closes the stage, so the saved remark is no longer a draft.
create or replace function public.complaint_saved_remark_clear()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.complaint_saved_remark where complaint_id = new.complaint_id and stage = new.stage;
  return new;
end;
$$;
drop trigger if exists complaint_approval_clear_saved_remark on public.complaint_approval;
create trigger complaint_approval_clear_saved_remark
  after insert on public.complaint_approval
  for each row execute function public.complaint_saved_remark_clear();

notify pgrst, 'reload schema';
