-- Factory response on a complaint.
--
-- Optional: blank until someone records it, then SATISFIED or DISSATISFIED.
-- The filer sets it when filing and may change it while the complaint can
-- still be edited (same rule as complaint_edit_rights).
--
-- Needs 20261124130000_complaint_edit.sql applied first.

alter table public.complaints
  add column if not exists factory_response text;

alter table public.complaints drop constraint if exists complaints_factory_response_check;
alter table public.complaints
  add constraint complaints_factory_response_check
  check (factory_response is null or factory_response in ('SATISFIED', 'DISSATISFIED'));

-- p_is_edit = false: the first save, straight after filing. Nothing is logged
-- and the version stays as it is.
-- p_is_edit = true: an edit. A changed value raises the version and is written
-- to complaint_edit_log, like every other edit.
create or replace function public.complaint_set_factory_response(p_complaint uuid, p_response text, p_is_edit boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  new_response text := nullif(trim(coalesce(p_response, '')), '');
  editor text;
begin
  if new_response is not null and new_response not in ('SATISFIED', 'DISSATISFIED') then
    raise exception 'Factory response must be Satisfied or Dissatisfied.';
  end if;

  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;

  if not coalesce((public.complaint_edit_rights(p_complaint) ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once an approver has decided on it.';
  end if;

  if new_response is not distinct from c.factory_response then
    return jsonb_build_object('changed', false, 'version', c.version);
  end if;

  if not p_is_edit then
    update public.complaints set factory_response = new_response where id = c.id;
    return jsonb_build_object('changed', true, 'version', c.version);
  end if;

  select name into editor from public.profiles where id = auth.uid();
  update public.complaints
  set factory_response = new_response, version = version + 1, edited_at = now(), edited_by_name = editor
  where id = c.id;
  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMPLAINT', auth.uid(), editor, c.version + 1,
          jsonb_build_object('factory_response', jsonb_build_object('from', c.factory_response, 'to', new_response)));
  return jsonb_build_object('changed', true, 'version', c.version + 1);
end;
$$;

revoke all on function public.complaint_set_factory_response(uuid, text, boolean) from public;
grant execute on function public.complaint_set_factory_response(uuid, text, boolean) to authenticated;
