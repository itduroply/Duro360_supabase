-- The factory team can attach one file (PDF, JPEG, PNG or WebP, up to 10 MB) when it approves.
--   * complaints.factory_file_path : where the file is stored, <complaint id>/factory-<name>.
--   * A factory team member may add <complaint id>/factory-<name> to a complaint that waits
--     on the factory team, and nothing else in the bucket.
-- The complaint-approvals function saves the path right after complaint_decide approves.

alter table public.complaints add column if not exists factory_file_path text;

create or replace function public.can_upload_complaint_factory_file(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  folder text := split_part(p_name, '/', 1);
  leaf text := split_part(p_name, '/', 2);
begin
  if folder !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     or leaf !~ '^factory-[A-Za-z0-9._-]+$'
     or split_part(p_name, '/', 3) <> '' then
    return false;
  end if;
  return public.is_complaint_factory_member()
     and exists (select 1 from public.complaints c where c.id = folder::uuid and c.status = 'PENDING_FACTORY');
end;
$$;
revoke all on function public.can_upload_complaint_factory_file(text) from public;
grant execute on function public.can_upload_complaint_factory_file(text) to authenticated;

drop policy if exists "complaint_docs_factory_insert" on storage.objects;
create policy "complaint_docs_factory_insert"
  on storage.objects for insert
  to authenticated
  with check (bucket_id = 'complaint-docs' and public.can_upload_complaint_factory_file(name));
