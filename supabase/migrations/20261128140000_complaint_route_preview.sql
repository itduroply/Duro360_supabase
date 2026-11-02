-- Who a complaint will go to, shown in the step display before it gets there.
--
-- manager: the filer's reporting manager (level 1).
-- level:   the manager the approval band picks for the complaint value
--          (level 2, 3 or 4). null when there is no one above level 1, which
--          means the step is skipped.
-- The value can still change when an approver edits it, so this is the route
-- as it stands now. Read only; nothing is saved.
-- Needs 20261128120000_complaint_compensation_factory_cn.sql applied first.

create or replace function public.complaint_route_preview(p_complaint uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  m_id uuid;
  m_name text;
  m_level integer;
  l_id uuid;
  l_name text;
  l_level integer;
  wanted integer;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found or not public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status) then
    return null;
  end if;

  select a.approver_id, a.approver_name, a.manager_level into m_id, m_name, m_level
  from public.complaint_manager_at(c.filed_by, 1) a;

  select b.manager_level into wanted
  from public.complaint_approval_band b
  where b.is_active and c.amount >= b.min_amount and (b.max_amount is null or c.amount <= b.max_amount)
  order by b.min_amount desc, b.manager_level desc
  limit 1;

  if wanted is not null then
    select a.approver_id, a.approver_name, a.manager_level into l_id, l_name, l_level
    from public.complaint_manager_at(c.filed_by, wanted) a;
  end if;

  return jsonb_build_object(
    'manager', case when m_id is null then null else jsonb_build_object('name', m_name, 'level', m_level) end,
    -- Same skip rule as complaint_decide: no one above the level 1 manager.
    'level', case
      when l_id is null or l_id is not distinct from m_id or l_level <= coalesce(m_level, 0) then null
      else jsonb_build_object('name', l_name, 'level', l_level)
    end
  );
end;
$$;
revoke all on function public.complaint_route_preview(uuid) from public;
grant execute on function public.complaint_route_preview(uuid) to authenticated;
