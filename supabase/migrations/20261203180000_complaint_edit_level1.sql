-- Edit rights, up to level 1. Who may edit a complaint:
--
--   Filer                 while the Coordinator has it and has not decided (unchanged)
--   Complaint Coordinator while it is with the Coordinator or the reporting manager (unchanged)
--   Reporting manager     NEW: while the complaint is waiting on them (level 1)
--
-- Once level 1 approves, nobody edits the complaint. Level 2, 3 and 4, the factory team and
-- the accounts team cannot edit. complaint_update, complaint_set_branch_remarks and
-- complaint_set_factory_response all ask complaint_edit_rights, so they follow this rule.
-- Needs 20261128130000_complaint_coordinator_edit.sql applied first.

create or replace function public.complaint_edit_rights(p_complaint uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  last_decision public.complaint_approval%rowtype;
  decided integer;
  can_complaint boolean := false;
  can_comment boolean := false;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found then
    return jsonb_build_object('canEditComplaint', false, 'canEditComment', false);
  end if;

  select count(*) into decided from public.complaint_approval where complaint_id = c.id;

  can_complaint :=
    -- The filer, before the Coordinator decides.
    (c.filed_by = auth.uid()
      and public.can_manage_complaints()
      and c.status = 'PENDING_COORDINATOR'
      and decided = 0)
    -- The Coordinator, until the reporting manager approves.
    or (public.is_complaint_coordinator()
      and c.status in ('PENDING_COORDINATOR', 'PENDING_MANAGER'))
    -- The reporting manager (level 1) the complaint is waiting on.
    or (c.status = 'PENDING_MANAGER' and c.current_approver_id = auth.uid());

  select * into last_decision from public.complaint_approval
  where complaint_id = c.id order by decided_at desc limit 1;
  can_comment := found
    and last_decision.approver_id = auth.uid()
    and last_decision.decision = 'APPROVED'
    and last_decision.stage in ('MANAGER', 'LEVEL', 'FACTORY')
    and c.status in ('PENDING_LEVEL', 'PENDING_FACTORY', 'PENDING_ACCOUNTS');

  return jsonb_build_object(
    'canEditComplaint', can_complaint,
    'canEditComment', can_comment,
    'comment', case when can_comment then last_decision.reason end
  );
end;
$$;

-- Files added while editing: the edit form uploads new files to <complaint id>/<name> first.
-- Anyone who may edit the complaint (complaint_edit_rights) may upload to its folder. This now
-- includes the reporting manager, not only the Coordinator.
create or replace function public.can_upload_complaint_edit_file(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  folder text := split_part(p_name, '/', 1);
begin
  if folder !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     or split_part(p_name, '/', 2) = ''
     or split_part(p_name, '/', 3) <> '' then
    return false;
  end if;
  return coalesce((public.complaint_edit_rights(folder::uuid) ->> 'canEditComplaint')::boolean, false);
end;
$$;
revoke all on function public.can_upload_complaint_edit_file(text) from public;
grant execute on function public.can_upload_complaint_edit_file(text) to authenticated;

notify pgrst, 'reload schema';
