-- Complaint routing change:
--   * Above the factory limit: reporting manager -> factory team -> level approver -> accounts.
--     A factory rejection closes the complaint, so the level approver never sees it.
--   * Up to the factory limit: reporting manager -> level approver -> accounts (unchanged).
--   * Level 1 rejection criteria: any ticked criterion rejects the complaint at the reporting manager step.

DROP FUNCTION IF EXISTS public.complaint_decide(uuid, uuid, text, text, integer, numeric, text, text);

CREATE OR REPLACE FUNCTION public.complaint_decide(p_actor uuid, p_complaint uuid, p_decision text, p_reason text, p_version integer DEFAULT NULL::integer, p_amount numeric DEFAULT NULL::numeric, p_cn_path text DEFAULT NULL::text, p_cn_number text DEFAULT NULL::text, p_criteria text[] DEFAULT NULL::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c public.complaints%rowtype;
  actor public.profiles%rowtype;
  stage text;
  reason text := nullif(trim(coalesce(p_reason, '')), '');
  -- The complaint value after this decision: the approver's change, or the stored amount.
  val numeric;
  editor_changes jsonb;
  wanted integer;
  r_id uuid;
  r_name text;
  r_level integer;
  v_cn_number text := nullif(trim(coalesce(p_cn_number, '')), '');
  factory_above numeric := public.complaint_factory_threshold();
  next_status text;
  n_approver_id uuid := null;
  n_approver_name text := null;
  n_level integer;
  n_requested integer;
  criteria_text text;
begin
  if p_decision not in ('APPROVED', 'REJECTED') then
    raise exception 'Invalid decision.';
  end if;
  if p_decision = 'REJECTED' and reason is null then
    raise exception 'A reason is needed to reject a complaint.';
  end if;

  select * into actor from public.profiles where id = p_actor and status = 'ACTIVE';
  if not found then
    raise exception 'Your profile is not active.';
  end if;

  select * into c from public.complaints where id = p_complaint for update;
  if not found then
    raise exception 'Complaint not found.';
  end if;

  if p_version is not null and p_version <> c.version then
    raise exception 'This complaint was edited after you opened it. Close it and open it again to see the latest details.';
  end if;

  if c.status = 'PENDING_COORDINATOR' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_coordinator_member m where m.profile_id = p_actor) then
      raise exception 'Only the Complaint Coordinator can act on this complaint.';
    end if;
    stage := 'COORDINATOR';
  elsif c.status = 'PENDING_MANAGER' then
    if c.current_approver_id is distinct from p_actor and actor.role <> 'SUPERADMIN' then
      raise exception 'This complaint is not waiting on you.';
    end if;
    stage := 'MANAGER';
  elsif c.status = 'PENDING_LEVEL' then
    if c.current_approver_id is distinct from p_actor and actor.role <> 'SUPERADMIN' then
      raise exception 'This complaint is not waiting on you.';
    end if;
    stage := 'LEVEL';
  elsif c.status = 'PENDING_FACTORY' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_factory_member m where m.profile_id = p_actor) then
      raise exception 'Only the factory team can act on this complaint.';
    end if;
    stage := 'FACTORY';
  elsif c.status = 'PENDING_ACCOUNTS' then
    if actor.role <> 'SUPERADMIN'
       and not exists (select 1 from public.complaint_accounts_member m where m.profile_id = p_actor) then
      raise exception 'Only the accounts team can act on this complaint.';
    end if;
    stage := 'ACCOUNTS';
  else
    raise exception 'This complaint is not waiting for approval.';
  end if;

  -- Level 1 (reporting manager) rejection criteria. Any ticked criterion rejects
  -- the complaint and closes it. The reason keeps the criteria with the remark.
  if p_criteria is not null and cardinality(p_criteria) > 0 then
    if stage <> 'MANAGER' then
      raise exception 'Rejection criteria apply only at the reporting manager step.';
    end if;
    if p_decision <> 'REJECTED' then
      raise exception 'A complaint that meets a rejection criterion can only be rejected.';
    end if;
    select string_agg(
             case k
               when 'ONE_SIDE_LAMINATION' then 'One-side lamination/veneer pasting'
               when 'OTHER_COMPANY_MATERIAL' then 'Use of other company material'
               when 'DEALER_GODOWN_DAMAGE' then 'Dealer godown handling damage'
               when 'MINOR_THICKNESS_VARIATION' then 'Minor thickness variation'
               when 'MINOR_PINHOLES' then 'Minor pinholes'
               when 'MINOR_CORE_GAPS' then 'Minor core gaps'
               else null
             end, '; ' order by o)
      into criteria_text
      from unnest(p_criteria) with ordinality as t(k, o);
    if criteria_text is null
       or (select count(*) from unnest(p_criteria) k
           where k not in ('ONE_SIDE_LAMINATION','OTHER_COMPANY_MATERIAL','DEALER_GODOWN_DAMAGE','MINOR_THICKNESS_VARIATION','MINOR_PINHOLES','MINOR_CORE_GAPS')) > 0 then
      raise exception 'Unknown rejection criterion.';
    end if;
    reason := 'Rejection criteria: ' || criteria_text || '. ' || coalesce(reason, '');
  end if;

  -- The complaint value: whoever approves may change it.
  val := c.amount;
  if p_decision = 'APPROVED' and p_amount is not null then
    val := round(p_amount, 2);
    if val <= 0 then
      raise exception 'Enter the complaint value.';
    end if;
  end if;

  -- What this stage must supply before it can approve.
  if p_decision = 'APPROVED' then
    if stage in ('MANAGER', 'FACTORY') then
      select b.manager_level into wanted
      from public.complaint_approval_band b
      where b.is_active and val >= b.min_amount and (b.max_amount is null or val <= b.max_amount)
      order by b.min_amount desc, b.manager_level desc
      limit 1;
      if wanted is null then
        raise exception 'No approval band covers this complaint value. Ask a Super Admin to set the bands.';
      end if;
    elsif stage = 'ACCOUNTS' then
      if p_cn_path is null or p_cn_path = ''
         or left(p_cn_path, length(c.id::text) + 4) <> c.id::text || '/cn-'
         or not exists (select 1 from storage.objects where bucket_id = 'complaint-docs' and name = p_cn_path) then
        raise exception 'Attach the CN copy to approve and close this complaint.';
      end if;
    end if;
  end if;

  insert into public.complaint_approval (complaint_id, stage, manager_level, approver_id, approver_name, decision, reason)
  values (c.id, stage, case when stage in ('MANAGER', 'LEVEL') then c.manager_level end, p_actor, actor.name, p_decision, reason);

  -- A changed value is saved and logged like any other edit.
  if val is distinct from c.amount then
    update public.complaints
      set amount = val, version = version + 1, edited_at = now(), edited_by_name = actor.name
      where id = c.id;
    editor_changes := jsonb_build_object('amount', jsonb_build_object('from', c.amount, 'to', val));
    insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
    values (c.id, 'COMPLAINT', p_actor, actor.name, c.version + 1, editor_changes);
  end if;

  if p_decision = 'REJECTED' then
    next_status := 'REJECTED';
    update public.complaints
      set status = next_status, rejection_reason = reason, current_approver_id = null, current_approver_name = null
      where id = c.id;

  elsif stage = 'ACCOUNTS' then
    next_status := 'CLOSED';
    update public.complaints
      set status = next_status, approved_at = now(), closed_at = now(),
          cn_path = p_cn_path, cn_number = v_cn_number,
          current_approver_id = null, current_approver_name = null
      where id = c.id;

  else
    n_level := c.manager_level;
    n_requested := c.requested_level;

    if stage = 'COORDINATOR' then
      -- Level 1: the filer's own reporting manager. With none, a Super Admin acts.
      select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
      from public.complaint_manager_at(c.filed_by, 1, coalesce(c.branch_name, c.selling_branch)) m;
      next_status := 'PENDING_MANAGER';
      n_approver_id := r_id;
      n_approver_name := coalesce(r_name, 'Super Admin (no reporting manager found)');
      n_level := r_level;
      n_requested := null;

    elsif stage = 'MANAGER' then
      -- Above the factory limit the complaint goes to the factory team first.
      -- The level approver sees it only after the factory approves.
      n_requested := wanted;
      if val > factory_above then
        next_status := 'PENDING_FACTORY';
        n_approver_name := 'Factory team';
      else
        select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
        from public.complaint_manager_at(c.filed_by, wanted, coalesce(c.branch_name, c.selling_branch)) m;
        if r_id is not null and r_id <> p_actor and r_level > coalesce(c.manager_level, 0) then
          next_status := 'PENDING_LEVEL';
          n_approver_id := r_id;
          n_approver_name := r_name;
          n_level := r_level;
        else
          next_status := 'PENDING_ACCOUNTS';
          n_approver_name := 'Accounts team';
        end if;
      end if;

    elsif stage = 'LEVEL' then
      next_status := 'PENDING_ACCOUNTS';
      n_approver_name := 'Accounts team';

    else
      -- FACTORY approved: now the level approver for the complaint value, else accounts.
      -- manager_level still holds the reporting manager's level.
      select m.approver_id, m.approver_name, m.manager_level into r_id, r_name, r_level
      from public.complaint_manager_at(c.filed_by, wanted, coalesce(c.branch_name, c.selling_branch)) m;
      n_requested := wanted;
      if r_id is not null and r_id <> p_actor and r_level > coalesce(c.manager_level, 0) then
        next_status := 'PENDING_LEVEL';
        n_approver_id := r_id;
        n_approver_name := r_name;
        n_level := r_level;
      else
        next_status := 'PENDING_ACCOUNTS';
        n_approver_name := 'Accounts team';
      end if;
    end if;

    update public.complaints
      set status = next_status,
          current_approver_id = n_approver_id,
          current_approver_name = n_approver_name,
          manager_level = n_level,
          requested_level = n_requested
      where id = c.id;
  end if;

  return jsonb_build_object(
    'complaintId', c.id,
    'complaintNo', c.complaint_no,
    'stage', stage,
    'decision', p_decision,
    'status', next_status,
    'reason', reason,
    'filedBy', c.filed_by,
    'actorName', actor.name
  );
end;
$function$
;
