-- Termite questions on a complaint. Asked when Termite is picked as the primary or secondary
-- nature of any product line. Saved by their own call right after filing (same pattern as
-- complaint_set_factory_response), so file_complaint does not change.
--
-- complaints.termite_checks holds the answers, each 'YES' or 'NO':
--   { "moisture": .., "seepage": .., "other_brands": .., "other_brands_affected": .. }
--   moisture               Is there any visible moisture or dampness on the affected plywood?
--   seepage                Is there any water seepage or leakage at or around the installation site?
--   other_brands           Are products of other brands used along with Duroply products?
--   other_brands_affected  If yes, are they also affected by termites? (only when other_brands = YES)

alter table public.complaints
  add column if not exists termite_checks jsonb;

create or replace function public.complaint_set_termite_checks(p_complaint uuid, p_checks jsonb, p_is_edit boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  new_checks jsonb;
  k text;
  editor text;
begin
  -- Keep only the four known answers; each must be YES or NO.
  if p_checks is null or p_checks = '{}'::jsonb then
    new_checks := null;
  else
    new_checks := '{}'::jsonb;
    foreach k in array array['moisture', 'seepage', 'other_brands', 'other_brands_affected'] loop
      if p_checks ? k and nullif(p_checks ->> k, '') is not null then
        if p_checks ->> k not in ('YES', 'NO') then
          raise exception 'Termite answers must be Yes or No.';
        end if;
        new_checks := new_checks || jsonb_build_object(k, p_checks ->> k);
      end if;
    end loop;
    -- The follow-up is kept only when other brands are used.
    if new_checks ->> 'other_brands' is distinct from 'YES' then
      new_checks := new_checks - 'other_brands_affected';
    end if;
    if new_checks = '{}'::jsonb then new_checks := null; end if;
  end if;

  select * into c from public.complaints where id = p_complaint for update;
  if not found then raise exception 'Complaint not found.'; end if;

  if not coalesce((public.complaint_edit_rights(p_complaint) ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once an approver has decided on it.';
  end if;

  if new_checks is not distinct from c.termite_checks then
    return jsonb_build_object('changed', false, 'version', c.version);
  end if;

  if not p_is_edit then
    update public.complaints set termite_checks = new_checks where id = c.id;
    return jsonb_build_object('changed', true, 'version', c.version);
  end if;

  select name into editor from public.profiles where id = auth.uid();
  update public.complaints
  set termite_checks = new_checks, version = version + 1, edited_at = now(), edited_by_name = editor
  where id = c.id;
  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMPLAINT', auth.uid(), editor, c.version + 1,
          jsonb_build_object('termite_checks', jsonb_build_object('from', c.termite_checks, 'to', new_checks)));
  return jsonb_build_object('changed', true, 'version', c.version + 1);
end;
$$;

revoke all on function public.complaint_set_termite_checks(uuid, jsonb, boolean) from public;
grant execute on function public.complaint_set_termite_checks(uuid, jsonb, boolean) to authenticated;
