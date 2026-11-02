-- The Complaint Coordinator may edit a complaint until the reporting manager
-- (level 1) approves it.
--
--   Filer         edits only while the Coordinator has the complaint, before the
--                 Coordinator decides (unchanged).
--   Coordinator   edits while the complaint is with the Coordinator and while it
--                 is with the reporting manager. Once level 1 approves, nobody
--                 edits the complaint any more (approvers still change the value
--                 and their own comment when they approve).
--
-- complaint_update, complaint_set_branch_remarks and complaint_set_factory_response
-- all ask complaint_edit_rights, so they follow this rule without a change.
-- Needs 20261128120000_complaint_compensation_factory_cn.sql applied first.

-- ── Who can read a complaint: the Coordinator also sees it at level 1 ──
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
      or (p_status in ('PENDING_COORDINATOR', 'PENDING_MANAGER', 'CLOSED') and public.is_complaint_coordinator())
      or (p_status = 'PENDING_FACTORY' and public.is_complaint_factory_member())
      or (p_status in ('PENDING_ACCOUNTS', 'CLOSED') and public.is_complaint_accounts_member())
      or public.complaint_acted_by_me(p_id)
$$;

-- ── Edit rights ───────────────────────────────────────────────────────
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
      and c.status in ('PENDING_COORDINATOR', 'PENDING_MANAGER'));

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

-- ── Files added while editing ─────────────────────────────────────────
-- The edit form uploads new files to <complaint id>/<name> first. The filer
-- may do this through the complaints permission; the Coordinator may do it
-- only while complaint_edit_rights lets them edit that complaint.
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
  return public.is_complaint_coordinator()
     and coalesce((public.complaint_edit_rights(folder::uuid) ->> 'canEditComplaint')::boolean, false);
end;
$$;
revoke all on function public.can_upload_complaint_edit_file(text) from public;
grant execute on function public.can_upload_complaint_edit_file(text) to authenticated;

drop policy if exists "complaint_docs_coordinator_insert" on storage.objects;
create policy "complaint_docs_coordinator_insert"
  on storage.objects for insert
  to authenticated
  with check (bucket_id = 'complaint-docs' and public.can_upload_complaint_edit_file(name));
