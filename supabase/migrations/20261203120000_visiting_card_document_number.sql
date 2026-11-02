-- Visiting Card: the admin enters a document number and dispatches the requisition.
-- The document number is needed to dispatch (complete). It is not needed to reject.
-- Otherwise vc_decide_admin is the same as in 20261201140000_visiting_card_requisitions.sql.

alter table public.visiting_card_requisitions add column if not exists document_number text;

-- The old three-argument version is removed so the API has one function to call.
drop function if exists public.vc_decide_admin(uuid, boolean, text);

create or replace function public.vc_decide_admin(
  p_id uuid, p_complete boolean, p_remarks text default null, p_document_number text default null
)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  r public.visiting_card_requisitions;
  me_name text;
  doc text := nullif(btrim(coalesce(p_document_number, '')), '');
begin
  if not public.vc_is_admin() then raise exception 'Only a Visiting Card admin can decide this.'; end if;
  if not p_complete and length(btrim(coalesce(p_remarks, ''))) = 0 then
    raise exception 'Give a reason when you reject.';
  end if;
  if p_complete and doc is null then
    raise exception 'Enter the document number to dispatch.';
  end if;
  select * into r from public.visiting_card_requisitions where id = p_id for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if r.status <> 'PENDING_ADMIN' then raise exception 'This requisition is not waiting for the admin.'; end if;
  select name into me_name from public.profiles where id = auth.uid();
  update public.visiting_card_requisitions
  set admin_id = auth.uid(), admin_name = me_name,
      admin_decision = case when p_complete then 'COMPLETED' else 'REJECTED' end,
      admin_remarks = nullif(btrim(coalesce(p_remarks, '')), ''),
      document_number = case when p_complete then doc end,
      admin_decided_at = now(),
      status = case when p_complete then 'COMPLETED' else 'REJECTED' end
  where id = p_id;
end;
$$;
revoke all on function public.vc_decide_admin(uuid, boolean, text, text) from public, anon;
grant execute on function public.vc_decide_admin(uuid, boolean, text, text) to authenticated;

notify pgrst, 'reload schema';
