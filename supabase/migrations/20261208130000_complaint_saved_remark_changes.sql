-- Saved remarks now also keep the list of changes made in the same Save ("Amount: 5000 -> 6500").
-- Run after 20261208120000_complaint_saved_remarks.sql.
-- A second Save at the same stage adds its changes to the list.

alter table public.complaint_saved_remark
  add column if not exists changes jsonb not null default '[]'::jsonb;

drop function if exists public.complaint_save_remark(uuid, text);

create or replace function public.complaint_save_remark(p_complaint uuid, p_remarks text, p_changes jsonb default '[]'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  v_text text := nullif(btrim(coalesce(p_remarks, '')), '');
  v_changes jsonb := case when jsonb_typeof(p_changes) = 'array' then p_changes else '[]'::jsonb end;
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
  if jsonb_array_length(v_changes) > 50 then raise exception 'Too many changes in one save.'; end if;

  select name into v_name from public.profiles where id = auth.uid();
  insert into public.complaint_saved_remark (complaint_id, stage, manager_level, remarks, changes, author_id, author_name, saved_at)
  values (p_complaint, v_stage, case when v_stage in ('MANAGER', 'LEVEL') then c.manager_level end, v_text, v_changes, auth.uid(), v_name, now())
  on conflict (complaint_id, stage) do update
    set remarks = excluded.remarks, manager_level = excluded.manager_level,
        changes = public.complaint_saved_remark.changes || excluded.changes,
        author_id = excluded.author_id, author_name = excluded.author_name, saved_at = excluded.saved_at
  returning * into r;
  return to_jsonb(r);
end;
$$;
revoke all on function public.complaint_save_remark(uuid, text, jsonb) from public, anon;
grant execute on function public.complaint_save_remark(uuid, text, jsonb) to authenticated;

notify pgrst, 'reload schema';
