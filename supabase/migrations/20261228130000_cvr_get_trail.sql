-- Customer/Vendor Requisition: the approval stepper on the form.
-- cvr_get now also returns:
--   trail        every status change of the record, oldest first: action, from, to, who, when, remark
--   waiting_with the names of the people who can act at the record's current step
-- Everyone who may open the record sees these. The full field-by-field history (cvr_history)
-- stays Super Admin only.
-- Needs 20261228120000_customer_approval_order.sql first. Run once in the Supabase SQL editor. Safe to run again.

create or replace function public.cvr_get(p_id bigint)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  a public.cvr_applications;
  v_owner boolean;
  v_approver boolean;
  s record;
  v_wait uuid[] := '{}';
begin
  select * into a from public.cvr_applications where id = p_id;
  if not found or not public.cvr_can_use() then return null; end if;
  v_owner := a.submitted_by_user_id = auth.uid();
  v_approver := public.cvr_is_approver_for(a.party_type);
  if not (public.cvr_is_superadmin() or v_approver or v_owner) then return null; end if;

  -- Who the record waits with now.
  if a.party_type = 'Vendor' then
    select * into s from public.vr_step(a.status, a.current_level);
    if s.step_type is not null then v_wait := array(select public.vr_step_users(s.step_type, s.layer)); end if;
  else
    select * into s from public.cvr_step(a.status, a.current_level);
    if s.step_type is not null then v_wait := array(select public.cvr_step_users(s.step_type, s.layer)); end if;
  end if;

  return to_jsonb(a) || jsonb_build_object(
    'submitted_by_name', (select p.name from public.profiles p where p.id = a.submitted_by_user_id),
    'submitted_by_employee_id', (select p.employee_id from public.profiles p where p.id = a.submitted_by_user_id),
    'actions', case when a.party_type = 'Vendor' then public.vr_actions(a.status, a.current_level) else public.cvr_actions(a.status, a.current_level) end,
    'can_edit', public.cvr_is_superadmin() or v_approver or v_owner,
    'can_delete', a.status in ('Draft', 'New', 'Disapproved') and (public.cvr_is_superadmin() or v_owner),
    'trail', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'action', l.action, 'from', l.from_status, 'to', l.to_status,
               'by', l.actor_name, 'byId', l.actor_userid, 'at', l.created_at, 'remark', l.remarks
             ) order by l.created_at, l.id), '[]'::jsonb)
      from public.cvr_activity_log l
      -- created_at: an id can come back after a delete, so skip log rows older than this record.
      where l.record_id = a.id and l.to_status is not null and l.created_at >= a.created_at
    ),
    'waiting_with', (
      select coalesce(jsonb_agg(p.name order by p.name), '[]'::jsonb)
      from public.profiles p where p.id = any (v_wait) and p.status = 'ACTIVE'
    )
  );
end;
$$;

notify pgrst, 'reload schema';
