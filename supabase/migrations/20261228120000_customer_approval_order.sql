-- Customer Requisition: new approval order.
--
--   Draft -> Submitted                      requester submits
--   MIS                                     'MIS-L1 Approved'
--   VP (Vice President)                     'VP Approved'
--   Accounts layers (levels 1, 2 ...)      'Accounts L<n> Approved' between layers, 'ACC-L1 Approved' after the last
--   EDP, with the ERP Code                  'Complete'
--   Disapprove at any step                  back to 'Draft'
--
-- Each step can have several people (app_approval_routing, app_key 'customer_requisition').
-- Any one of them can act; the record then moves to the next step. MIS rows of any level
-- count as the one MIS step. The old MIS level 2 and 3 steps, and EDP completing early,
-- are gone. No status is new, so the status check needs no change.
--
-- Needs 20261227120000_vendor_requisition.sql first. Vendor records keep their own flow.
-- Run once in the Supabase SQL editor. Safe to run again.

-- The people who may act at a step. For Accounts pass the layer (null = every Accounts row).
create or replace function public.cvr_step_users(p_type text, p_layer integer default null)
returns setof uuid
language sql stable security definer set search_path = public
as $$
  select distinct r.user_id from public.cvr_routing() r
  where case p_type
    when 'C-MIS-L1' then r.role_type = 'MIS'
    when 'C-VP' then r.role_type = 'VP'
    when 'C-ACC-L1' then r.role_type = 'Accounts' and (p_layer is null or r.level in (0, p_layer))
    when 'C-EDP-L1' then r.role_type = 'EDP'
    else false
  end
$$;

-- The step a record waits at, from its status: (type, layer). No row = nothing to approve.
create or replace function public.cvr_step(p_status text, p_current_level integer)
returns table (step_type text, layer integer)
language plpgsql stable security definer set search_path = public
as $$
declare
  v_layers integer[];
begin
  if p_status = 'VP Approved' or p_status ~ '^Accounts L[0-9]+ Approved$' then
    v_layers := public.cvr_accounts_layers();
    if cardinality(v_layers) = 0 then return; end if;
    step_type := 'C-ACC-L1';
    layer := case when p_current_level is not null and p_current_level = any (v_layers) then p_current_level else v_layers[1] end;
    return next;
    return;
  end if;
  step_type := case p_status
    when 'Submitted' then 'C-MIS-L1'
    when 'MIS-L1 Approved' then 'C-VP'
    when 'ACC-L1 Approved' then 'C-EDP-L1'
  end;
  if step_type is not null then
    layer := null;
    return next;
  end if;
end;
$$;

-- What a person may do with a record now: only people routed to its CURRENT step act.
create or replace function public.cvr_actions(p_status text, p_current_level integer, p_uid uuid default auth.uid())
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  s record;
  v_type text;
  v_approve boolean := false;
  v_disapprove boolean := false;
  v_complete boolean := false;
begin
  select * into s from public.cvr_step(p_status, p_current_level);
  if s.step_type is not null and p_uid in (select public.cvr_step_users(s.step_type, s.layer)) then
    v_type := s.step_type;
    v_disapprove := true;
    if s.step_type = 'C-EDP-L1' then v_complete := true; else v_approve := true; end if;
  end if;
  return jsonb_build_object('approve', v_approve, 'disapprove', v_disapprove, 'complete', v_complete, 'type', v_type);
end;
$$;

-- The latest step this person has a routing row for (null = not an approver).
create or replace function public.cvr_approval_type(p_uid uuid default auth.uid())
returns text
language sql stable security definer set search_path = public
as $$
  select t.step_type from (values
    (1, 'C-MIS-L1', 'MIS'),
    (2, 'C-VP', 'VP'),
    (3, 'C-ACC-L1', 'Accounts'),
    (4, 'C-EDP-L1', 'EDP')
  ) as t (ord, step_type, role)
  where exists (select 1 from public.cvr_routing() r where r.user_id = p_uid and r.role_type = t.role)
  order by t.ord desc
  limit 1
$$;

create or replace function public.cvr_access()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  me record;
begin
  select p.id, p.name, p.employee_id, p.designation, p.email into me from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE';
  if not found then raise exception 'Your account is not active.'; end if;
  return jsonb_build_object(
    'canUse', public.cvr_can_use(),
    'isSuperAdmin', public.cvr_is_superadmin(),
    'approvalType', public.cvr_approval_type(),
    'vendorApprovalType', public.vr_approval_type(),
    'me', jsonb_build_object('id', me.id, 'name', me.name, 'employeeId', me.employee_id, 'designation', me.designation, 'email', me.email),
    'missingApprovers', (
      select coalesce(jsonb_agg(m), '[]'::jsonb) from (
        select 'MIS' as m where not exists (select public.cvr_step_users('C-MIS-L1'))
        union all select 'VP' where not exists (select public.cvr_step_users('C-VP'))
        union all select 'Accounts' where cardinality(public.cvr_accounts_layers()) = 0
        union all select 'EDP' where not exists (select public.cvr_step_users('C-EDP-L1'))
      ) x
    ),
    'vendorMissingApprovers', (
      select coalesce(jsonb_agg(m), '[]'::jsonb) from (
        select 'Accounts' as m where cardinality(public.vr_accounts_layers()) = 0
        union all select 'EDP' where not exists (select public.vr_step_users('V-EDP'))
      ) x
    )
  );
end;
$$;


-- ── save: customer submit now needs MIS, VP, Accounts and EDP, and mails MIS ──
create or replace function public.cvr_save(p_id bigint, p jsonb, p_status text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v public.cvr_applications;
  cur public.cvr_applications;
  v_id bigint := p_id;
  v_no text;
  v_layers integer[];
  v_missing text[] := '{}';
  v_mail uuid;
  v_erp_ok boolean := public.cvr_is_superadmin() or public.cvr_approval_type() = 'C-EDP-L1';
  v_req text;
  v_vendor boolean;
  v_label text;
begin
  if not public.cvr_can_use() then raise exception 'You have not been given access to Customer/Vendor Requisition.'; end if;
  if p_status not in ('Draft', 'Submitted') then raise exception 'Unknown status.'; end if;
  v := jsonb_populate_record(null::public.cvr_applications, p);
  v.party_type := coalesce(nullif(btrim(v.party_type), ''), 'Customer');
  if v.party_type not in ('Customer', 'Vendor') then raise exception 'Unknown party type.'; end if;
  if v.erp_code is not null then v.erp_code := upper(btrim(v.erp_code)); end if;
  if nullif(v.erp_code, '') is null then v.erp_code := null; end if;

  if p_id is not null then
    select * into cur from public.cvr_applications where id = p_id for update;
    if not found then raise exception 'Record not found.'; end if;
    -- A record keeps the type it was made with.
    v.party_type := cur.party_type;
    if not (public.cvr_is_superadmin() or public.cvr_is_approver_for(cur.party_type) or cur.submitted_by_user_id = auth.uid()) then
      raise exception 'You do not have permission to edit this application.';
    end if;
    -- Only EDP or the Super Admin may change the ERP Code.
    if not v_erp_ok then v.erp_code := cur.erp_code; end if;
  elsif not v_erp_ok then
    v.erp_code := null;
  end if;

  v_vendor := v.party_type = 'Vendor';
  v_label := case when v_vendor then 'Vendor Requisition' else 'Customer Requisition' end;

  if p_status = 'Submitted' then
    if v_vendor then
      -- Ven-V.html's submit checks.
      foreach v_req in array array['vendor_group', 'category', 'party_name', 'email', 'gst_status', 'vendor_gst_category', 'pan',
                                   'tds_type', 'tds_section', 'billing_addr1', 'billing_city', 'billing_pin', 'billing_state'] loop
        if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'Please fill in all required fields (%).', v_req; end if;
      end loop;
      if v.gst_status = 'Registered' then
        foreach v_req in array array['gst_type', 'gst_state'] loop
          if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'Please fill in all required fields (%).', v_req; end if;
        end loop;
      end if;
      if v.msme_registered = 'Yes' then
        foreach v_req in array array['msme_category', 'udyam_no', 'udyam_date', 'msme_cert_image_b64'] loop
          if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'MSME details are required when registered under MSME (%).', v_req; end if;
        end loop;
      end if;
    else
      -- Cust-Ven-C.html's submit checks.
      foreach v_req in array array['category', 'party_name', 'constitution', 'email', 'gst_type', 'gst_status', 'pan', 'gst_state'] loop
        if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'Please fill in all required fields (%).', v_req; end if;
      end loop;
      foreach v_req in array array['billing_addr1', 'billing_city', 'billing_pin', 'billing_state', 'contact_person', 'mobile', 'sales_person_id', 'zone', 'market_name', 'cluster_name'] loop
        if nullif(btrim(coalesce(to_jsonb(v)->>v_req, '')), '') is null then raise exception 'Please fill in all required fields (%).', v_req; end if;
      end loop;
      if jsonb_array_length(coalesce(v.proprietors, '[]'::jsonb)) = 0 then raise exception 'At least one Proprietor/Partner row required'; end if;
    end if;
    if v.pan !~ '^[A-Z]{5}[0-9]{4}[A-Z]$' then raise exception 'Invalid PAN format (AAAAA9999A)'; end if;
    if v.gst_status = 'Registered' and coalesce(v.gst_no, '') !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9]Z[A-Z0-9]$' then
      raise exception 'Invalid GST number format';
    end if;
    -- An approver is needed at every step that cannot be skipped.
    if v_vendor then
      v_layers := public.vr_accounts_layers();
      if cardinality(v_layers) = 0 then v_missing := v_missing || 'Accounts'; end if;
      if not exists (select public.vr_step_users('V-EDP')) then v_missing := v_missing || 'EDP'; end if;
    else
      if not exists (select public.cvr_step_users('C-MIS-L1')) then v_missing := v_missing || 'MIS'; end if;
      if not exists (select public.cvr_step_users('C-VP')) then v_missing := v_missing || 'VP'; end if;
      v_layers := public.cvr_accounts_layers();
      if cardinality(v_layers) = 0 then v_missing := v_missing || 'Accounts'; end if;
      if not exists (select public.cvr_step_users('C-EDP-L1')) then v_missing := v_missing || 'EDP'; end if;
    end if;
    if cardinality(v_missing) > 0 then
      raise exception 'No approver is set up for: %. Ask the Super Admin to add them under Approvers.', array_to_string(v_missing, ', ');
    end if;
  end if;

  if p_id is null then
    v_no := public.cvr_next_app_number();
    insert into public.cvr_applications (app_number, submitted_by_user_id, party_type) values (v_no, auth.uid(), v.party_type) returning id into v_id;
  end if;

  update public.cvr_applications a set
    status = p_status,
    updated_by_user_id = auth.uid(),
    submitted_at = case when p_status = 'Submitted' then now() else a.submitted_at end,
    current_level = case when p_status = 'Submitted' then v_layers[1] else a.current_level end,
    party_type = v.party_type, enterprise_type = v.enterprise_type, category = v.category, party_name = v.party_name,
    constitution = v.constitution, constitution_other = v.constitution_other, selling_branch_id = v.selling_branch_id,
    dealership_area = v.dealership_area, dealership_state = v.dealership_state,
    zone = v.zone, market_name = v.market_name, cluster_name = v.cluster_name, type_of_city = v.type_of_city,
    billing_addr1 = v.billing_addr1, billing_addr2 = v.billing_addr2, billing_addr3 = v.billing_addr3,
    billing_city = v.billing_city, billing_state = v.billing_state, billing_pin = v.billing_pin,
    contact_person = v.contact_person, email = v.email, mobile = v.mobile, alt_mobile = v.alt_mobile, whatsapp = v.whatsapp,
    gst_type = v.gst_type, gst_status = v.gst_status, gst_no = v.gst_no, gst_state = v.gst_state, pan = v.pan,
    dealer_code = v.dealer_code, payment_terms_type = v.payment_terms_type, erp_code = v.erp_code,
    credit_limit = coalesce(v.credit_limit, 0), credit_days = coalesce(v.credit_days, 0), sales_person_id = v.sales_person_id,
    biz_nature = v.biz_nature, biz_date = v.biz_date, biz_year = v.biz_year, godown_area = v.godown_area,
    shop_type = v.shop_type, godown_type = v.godown_type, residence_type = v.residence_type,
    expected_business = v.expected_business, payment_terms = v.payment_terms,
    capacity_invest = v.capacity_invest, total_invest = v.total_invest, convicted = v.convicted, remarks = v.remarks,
    exp_brand_duro = coalesce(v.exp_brand_duro, false), exp_brand_tower = coalesce(v.exp_brand_tower, false),
    exp_brand_ntd = coalesce(v.exp_brand_ntd, false), exp_brand_other = coalesce(v.exp_brand_other, false),
    exp_brand_other_name = v.exp_brand_other_name,
    proprietors = coalesce(v.proprietors, '[]'), signatories = coalesce(v.signatories, '[]'),
    shipping_addresses = coalesce(v.shipping_addresses, '[]'), bank_details = coalesce(v.bank_details, '[]'),
    other_brands = coalesce(v.other_brands, '[]'), stockists = coalesce(v.stockists, '[]'),
    cheques = coalesce(v.cheques, '[]'), ref_details = coalesce(v.ref_details, '[]'),
    pan_image_b64 = v.pan_image_b64, pan_image_name = v.pan_image_name,
    gst_image_b64 = v.gst_image_b64, gst_image_name = v.gst_image_name,
    -- Vendor fields. The customer form does not send them, so they stay empty there.
    vendor_group = v.vendor_group, vendor_gst_category = v.vendor_gst_category,
    tds_type = v.tds_type, tds_section = v.tds_section, associated_employee_id = v.associated_employee_id,
    msme_registered = v.msme_registered, msme_category = v.msme_category, udyam_no = v.udyam_no, udyam_date = v.udyam_date,
    msme_cert_image_b64 = v.msme_cert_image_b64, msme_cert_image_name = v.msme_cert_image_name,
    kyc_aadhar_image_b64 = v.kyc_aadhar_image_b64, kyc_aadhar_image_name = v.kyc_aadhar_image_name,
    kyc_other1_image_b64 = v.kyc_other1_image_b64, kyc_other1_image_name = v.kyc_other1_image_name,
    kyc_other2_image_b64 = v.kyc_other2_image_b64, kyc_other2_image_name = v.kyc_other2_image_name
  where a.id = v_id
  returning * into cur;

  -- Submitted: mail the requester's manager and the first step (Vendor: Accounts, Customer: MIS).
  if p_status = 'Submitted' then
    v_mail := public.cvr_queue_mail(
      v_id,
      (case when v_vendor then array(select public.vr_step_users('V-ACC', cur.current_level))
            else array(select public.cvr_step_users('C-MIS-L1')) end)
        || public.cvr_manager_of(cur.submitted_by_user_id),
      format('[Action Required] %s %s submitted', v_label, cur.app_number),
      format(E'Dear Approver,\n\nA new %s %s has been submitted by %s and is pending your review.\n\nParty Name: %s\nParty Type: %s\n\nPlease login to the portal to review.\n\n— Duroply Portal',
             v_label, cur.app_number, coalesce((select p.name from public.profiles p where p.id = auth.uid()), ''), coalesce(cur.party_name, '—'), coalesce(cur.party_type, '—'))
    );
  end if;
  return jsonb_build_object('id', v_id, 'appNumber', cur.app_number, 'mailId', v_mail);
end;
$$;


-- ── approve / disapprove / complete ─────────────────────────────────
-- Vendor records go to vr_decide. Customer: MIS -> VP -> Accounts layers -> EDP.
create or replace function public.cvr_decide(p_id bigint, p_action text, p_remark text default null, p_erp_code text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  a public.cvr_applications;
  acts jsonb;
  v_type text;
  v_layers integer[];
  v_done integer;
  v_next integer;
  v_erp text := upper(btrim(coalesce(p_erp_code, '')));
  v_remark text := nullif(btrim(coalesce(p_remark, '')), '');
  v_mail uuid;
  v_ids uuid[];
  v_by text;
  s record;
begin
  if (select c.party_type from public.cvr_applications c where c.id = p_id) = 'Vendor' then
    return public.vr_decide(p_id, p_action, p_remark, p_erp_code);
  end if;

  select * into a from public.cvr_applications where id = p_id for update;
  if not found then raise exception 'Record not found'; end if;
  acts := public.cvr_actions(a.status, a.current_level);
  if not coalesce((acts->>p_action)::boolean, false) then
    raise exception 'You cannot do this for this request at its current stage.';
  end if;
  v_type := acts->>'type';
  v_by := case v_type when 'C-MIS-L1' then 'MIS' when 'C-VP' then 'VP' when 'C-ACC-L1' then 'Accounts' when 'C-EDP-L1' then 'EDP' end;

  if p_action = 'disapprove' then
    update public.cvr_applications set status = 'Draft', accounts_remarks = coalesce(v_remark, accounts_remarks), updated_by_user_id = auth.uid()
    where id = p_id;
    -- Tell the requester and everyone at the steps already passed.
    v_ids := array(
      select public.cvr_step_users(t) from unnest(case v_type
        when 'C-VP' then array['C-MIS-L1']
        when 'C-ACC-L1' then array['C-MIS-L1', 'C-VP']
        when 'C-EDP-L1' then array['C-MIS-L1', 'C-VP', 'C-ACC-L1']
        else array[]::text[] end) t
    ) || a.submitted_by_user_id;
    v_mail := public.cvr_queue_mail(p_id, v_ids,
      format('[Returned] Customer Requisition %s disapproved by %s', a.app_number, v_by),
      format(E'Dear All,\n\nCustomer Requisition %s (%s) has been disapproved by %s%s.\n\nThe request has been returned to Draft for revision.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_by, coalesce(' with remark: ' || v_remark, '')));
    return jsonb_build_object('status', 'Draft', 'mailId', v_mail);
  end if;

  if p_action = 'complete' then
    if v_erp = '' then raise exception 'Please enter ERP Code before marking Complete'; end if;
    if v_erp !~ '^[A-Z0-9]{1,10}$' then raise exception 'ERP Code must be max 10 alphanumeric characters'; end if;
    update public.cvr_applications set status = 'Complete', erp_code = v_erp, edp_completed_by = auth.uid(), edp_completed_at = now(),
      updated_by_user_id = auth.uid()
    where id = p_id;
    v_ids := array(select r.user_id from public.cvr_routing() r) || a.submitted_by_user_id || public.cvr_manager_of(a.submitted_by_user_id);
    v_mail := public.cvr_queue_mail(p_id, v_ids,
      format('Customer Requisition %s is now Complete', a.app_number),
      format(E'Dear All,\n\nCustomer Requisition %s (%s) has been marked Complete by EDP.\n\nERP Code: %s\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_erp));
    return jsonb_build_object('status', 'Complete', 'mailId', v_mail);
  end if;

  -- approve: MIS -> VP
  if v_type = 'C-MIS-L1' then
    update public.cvr_applications set status = 'MIS-L1 Approved', updated_by_user_id = auth.uid() where id = p_id;
    v_mail := public.cvr_queue_mail(p_id, array(select public.cvr_step_users('C-VP')),
      format('[Action Required] Customer Requisition %s approved by MIS', a.app_number),
      format(E'Dear Approver,\n\nCustomer Requisition %s (%s) has been approved by MIS and is now pending your review as VP.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—')));
    return jsonb_build_object('status', 'MIS-L1 Approved', 'mailId', v_mail);
  end if;

  v_layers := public.cvr_accounts_layers();

  -- approve: VP -> first Accounts layer
  if v_type = 'C-VP' then
    update public.cvr_applications set status = 'VP Approved', current_level = v_layers[1], updated_by_user_id = auth.uid() where id = p_id;
    v_mail := public.cvr_queue_mail(p_id, array(select public.cvr_step_users('C-ACC-L1', v_layers[1])),
      format('[Action Required] Customer Requisition %s approved by VP', a.app_number),
      format(E'Dear Approver,\n\nCustomer Requisition %s (%s) has been approved by the VP and is now pending your review in Accounts.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—')));
    return jsonb_build_object('status', 'VP Approved', 'mailId', v_mail);
  end if;

  if v_type <> 'C-ACC-L1' then raise exception 'Unknown approval type'; end if;

  -- approve: Accounts. A layer that is not the last passes the record to the next one.
  select * into s from public.cvr_step(a.status, a.current_level);
  v_done := coalesce(s.layer, v_layers[1]);
  select min(l) into v_next from unnest(v_layers) l where l > v_done;
  if v_next is not null then
    update public.cvr_applications set status = 'Accounts L' || v_done || ' Approved', current_level = v_next, updated_by_user_id = auth.uid()
    where id = p_id;
    v_mail := public.cvr_queue_mail(p_id, array(select public.cvr_step_users('C-ACC-L1', v_next)),
      format('[Action Required] Customer Requisition %s approved at Accounts level %s', a.app_number, v_done),
      format(E'Dear Approver,\n\nCustomer Requisition %s (%s) has been approved at Accounts level %s and is now pending your review at level %s.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_done, v_next));
    return jsonb_build_object('status', 'Accounts L' || v_done || ' Approved', 'mailId', v_mail);
  end if;

  update public.cvr_applications set status = 'ACC-L1 Approved', accounts_approved_by = auth.uid(), accounts_approved_at = now(),
    accounts_remarks = coalesce(v_remark, accounts_remarks), updated_by_user_id = auth.uid()
  where id = p_id;
  v_mail := public.cvr_queue_mail(p_id, array(select public.cvr_step_users('C-EDP-L1')),
    format('[Action Required] Customer Requisition %s approved by Accounts', a.app_number),
    format(E'Dear Approver,\n\nCustomer Requisition %s (%s) has been approved by Accounts and is now pending ERP Code entry by EDP.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
           a.app_number, coalesce(a.party_name, '—')));
  return jsonb_build_object('status', 'ACC-L1 Approved', 'mailId', v_mail);
end;
$$;

-- Approvers list in the new order.
create or replace function public.cvr_routing_list(p_app_key text default 'customer_requisition')
returns table (id bigint, role_type text, level integer, status text, user_id uuid, name text, employee_id text, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
  select r.id, r.role_type, r.level, r.status, r.user_id, p.name, p.employee_id, r.created_at
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id
  where public.cvr_is_superadmin() and r.app_key = p_app_key and p_app_key in ('customer_requisition', 'vendor_requisition')
    and r.branch_id is null
  order by case r.role_type when 'MIS' then 1 when 'VP' then 2 when 'Accounts' then 3 when 'EDP' then 4 else 5 end, r.level, p.name
$$;

-- Grants stay as before (create or replace keeps them); helpers stay closed to the screen.
do $$
declare
  f text;
begin
  foreach f in array array['cvr_step_users(text, integer)', 'cvr_step(text, integer)', 'cvr_actions(text, integer, uuid)', 'cvr_approval_type(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
  end loop;
end;
$$;

notify pgrst, 'reload schema';

-- Check: the steps in order. Expect C-MIS-L1, C-VP, C-ACC-L1 (once Accounts is set up), C-EDP-L1.
select s.status, (select step_type from public.cvr_step(s.status, null)) as waits_at
from (values ('Submitted'), ('MIS-L1 Approved'), ('VP Approved'), ('ACC-L1 Approved')) as s (status);
