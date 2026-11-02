-- Branch remarks on a complaint.
--
-- A second remarks field, beside "Dealer / Customer Remarks", for the branch
-- team's own note. The filer sets it when filing and may change it while the
-- complaint can still be edited (same rule as complaint_edit_rights).
--
-- Needs 20261124130000_complaint_edit.sql applied first.

alter table public.complaints
  add column if not exists branch_remarks text;

-- p_is_edit = false: the first save, straight after filing. Nothing is logged
-- and the version stays as it is.
-- p_is_edit = true: an edit. A changed note raises the version and is written
-- to complaint_edit_log, like every other edit.
create or replace function public.complaint_set_branch_remarks(p_complaint uuid, p_remarks text, p_is_edit boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  new_remarks text := nullif(trim(coalesce(p_remarks, '')), '');
  editor text;
begin
  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;

  if not coalesce((public.complaint_edit_rights(p_complaint) ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once an approver has decided on it.';
  end if;
  if length(coalesce(new_remarks, '')) > 2000 then
    raise exception 'Branch remarks are too long (2000 characters at most).';
  end if;

  if new_remarks is not distinct from c.branch_remarks then
    return jsonb_build_object('changed', false, 'version', c.version);
  end if;

  if not p_is_edit then
    update public.complaints set branch_remarks = new_remarks where id = c.id;
    return jsonb_build_object('changed', true, 'version', c.version);
  end if;

  select name into editor from public.profiles where id = auth.uid();
  update public.complaints
  set branch_remarks = new_remarks, version = version + 1, edited_at = now(), edited_by_name = editor
  where id = c.id;
  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMPLAINT', auth.uid(), editor, c.version + 1,
          jsonb_build_object('branch_remarks', jsonb_build_object('from', c.branch_remarks, 'to', new_remarks)));
  return jsonb_build_object('changed', true, 'version', c.version + 1);
end;
$$;

revoke all on function public.complaint_set_branch_remarks(uuid, text, boolean) from public;
grant execute on function public.complaint_set_branch_remarks(uuid, text, boolean) to authenticated;
