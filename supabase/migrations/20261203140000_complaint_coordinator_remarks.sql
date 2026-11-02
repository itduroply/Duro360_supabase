-- Coordinator remarks: a note the Complaint Coordinator (or a Super Admin) writes on the
-- edit page. It is saved on the complaint and shown to every approver.
--
--   complaint_set_coordinator_remarks(p_complaint, p_remarks) returns true when it changed.
--
-- Only a Coordinator or a Super Admin may write it, and only while the complaint can
-- still be edited (complaint_edit_rights), the same rule as the edit page itself.

alter table public.complaints add column if not exists coordinator_remarks text;

create or replace function public.complaint_set_coordinator_remarks(p_complaint uuid, p_remarks text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  v_text text := nullif(btrim(coalesce(p_remarks, '')), '');
  v_name text;
begin
  if not (public.vc_is_superadmin() or exists (
    select 1 from public.complaint_coordinator_member m where m.profile_id = auth.uid()
  )) then
    raise exception 'Only the Complaint Coordinator can write the Coordinator remarks.';
  end if;
  if v_text is not null and length(v_text) > 2000 then
    raise exception 'Coordinator remarks can be up to 2000 characters.';
  end if;

  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;
  if not coalesce((public.complaint_edit_rights(p_complaint) ->> 'canEditComplaint')::boolean, false) then
    raise exception 'You cannot edit this complaint.';
  end if;

  if c.coordinator_remarks is not distinct from v_text then
    return false;
  end if;

  select name into v_name from public.profiles where id = auth.uid();
  update public.complaints
    set coordinator_remarks = v_text, version = version + 1, edited_at = now(), edited_by_name = v_name
    where id = p_complaint;
  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (p_complaint, 'COMPLAINT', auth.uid(), v_name, c.version + 1,
          jsonb_build_object('coordinator_remarks', jsonb_build_object('from', c.coordinator_remarks, 'to', v_text)));
  return true;
end;
$$;
revoke all on function public.complaint_set_coordinator_remarks(uuid, text) from public, anon;
grant execute on function public.complaint_set_coordinator_remarks(uuid, text) to authenticated;

notify pgrst, 'reload schema';
