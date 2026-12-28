
create or replace function public.vr_routing()
returns table (user_id uuid, role_type text, level integer)
language sql stable security definer set search_path = public
as $$
  select r.user_id, r.role_type, r.level
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id and p.status = 'ACTIVE'
  where r.app_key = 'vendor_requisition' and r.status = 'Active' and r.branch_id is null
$$;

create or replace function public.vr_is_approver(p_uid uuid default auth.uid())
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.vr_routing() r where r.user_id = p_uid)
$$;

-- Accounts layers, lowest first. Only level-0 rows means one step: {0}. Empty = nobody set up.
create or replace function public.vr_accounts_layers()
returns integer[]
language sql stable security definer set search_path = public
as $$
  select case
    when exists (select 1 from public.vr_routing() r where r.role_type = 'Accounts' and r.level >= 1)
      then (select array_agg(distinct r.level order by r.level) from public.vr_routing() r where r.role_type = 'Accounts' and r.level >= 1)
    when exists (select 1 from public.vr_routing() r where r.role_type = 'Accounts' and r.level = 0)
      then array[0]
    else '{}'::integer[]
  end
$$;

-- 'V-ACC' (Accounts, pass the layer; null = every Accounts row) or 'V-EDP'.
create or replace function public.vr_step_users(p_type text, p_layer integer default null)
returns setof uuid
language sql stable security definer set search_path = public
as $$
  select distinct r.user_id from public.vr_routing() r
  where case p_type
    when 'V-ACC' then r.role_type = 'Accounts' and (p_layer is null or r.level in (0, p_layer))
    when 'V-EDP' then r.role_type = 'EDP'
    else false
  end
$$;

-- The step a vendor record waits at: (type, layer). No row = nothing to approve.
create or replace function public.vr_step(p_status text, p_current_level integer)
returns table (step_type text, layer integer)
language plpgsql stable security definer set search_path = public
as $$
declare
  v_layers integer[];
begin
  if p_status = 'Submitted' or p_status ~ '^Accounts L[0-9]+ Approved$' then
    v_layers := public.vr_accounts_layers();
    if cardinality(v_layers) = 0 then return; end if;
    step_type := 'V-ACC';
    layer := case when p_current_level is not null and p_current_level = any (v_layers) then p_current_level else v_layers[1] end;
    return next;
    return;
  end if;
  if p_status = 'ACC-L1 Approved' then
    step_type := 'V-EDP';
    layer := null;
    return next;
  end if;
end;
$$;

create or replace function public.vr_actions(p_status text, p_current_level integer, p_uid uuid default auth.uid())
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
  select * into s from public.vr_step(p_status, p_current_level);
  if s.step_type is not null and p_uid in (select public.vr_step_users(s.step_type, s.layer)) then
    v_type := s.step_type;
    v_disapprove := true;
    if s.step_type = 'V-EDP' then v_complete := true; else v_approve := true; end if;
  end if;
  return jsonb_build_object('approve', v_approve, 'disapprove', v_disapprove, 'complete', v_complete, 'type', v_type);
end;
$$;

-- 'V-EDP', 'V-ACC' or null.
create or replace function public.vr_approval_type(p_uid uuid default auth.uid())
returns text
language sql stable security definer set search_path = public
as $$
  select case
    when exists (select 1 from public.vr_routing() r where r.user_id = p_uid and r.role_type = 'EDP') then 'V-EDP'
    when exists (select 1 from public.vr_routing() r where r.user_id = p_uid and r.role_type = 'Accounts') then 'V-ACC'
  end
$$;

-- ── access: vendor approvers may use the module too ─────────────────
create or replace function public.cvr_can_use()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.cvr_is_superadmin()
      or public.cvr_is_approver()
      or public.vr_is_approver()
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE' and p.permissions ? 'customerRequisition')
$$;

-- An approver of the record's own type.
create or replace function public.cvr_is_approver_for(p_party_type text, p_uid uuid default auth.uid())
returns boolean
language sql stable security definer set search_path = public
as $$
  select case when p_party_type = 'Vendor' then public.vr_is_approver(p_uid) else public.cvr_is_approver(p_uid) end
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
        select 'Accounts' as m where cardinality(public.cvr_accounts_layers()) = 0
        union all select 'MIS level 1' where not exists (select public.cvr_step_users('C-MIS-L1'))
        union all select 'VP' where not exists (select public.cvr_step_users('C-VP'))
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

-- ── list and read ───────────────────────────────────────────────────
-- p_party_type 'Customer' or 'Vendor'. The Super Admin and that type's approvers see every
-- record of the type; everyone else sees their own.
drop function if exists public.cvr_list();
create or replace function public.cvr_list(p_party_type text default 'Customer')
returns table (id bigint, app_number text, party_name text, party_type text, category text, zone text,
               created_at timestamptz, status text, submitted_by_user_id uuid, vendor_group text, billing_city text, vendor_code text)
language sql stable security definer set search_path = public
as $$
  select a.id, a.app_number, a.party_name, a.party_type, a.category, a.zone, a.created_at, a.status, a.submitted_by_user_id,
         a.vendor_group, a.billing_city, a.vendor_code
  from public.cvr_applications a
  where public.cvr_can_use()
    and a.party_type = coalesce(p_party_type, 'Customer')
    and (public.cvr_is_superadmin() or public.cvr_is_approver_for(a.party_type) or a.submitted_by_user_id = auth.uid())
  order by a.created_at desc
$$;

create or replace function public.cvr_get(p_id bigint)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  a public.cvr_applications;
  v_owner boolean;
  v_approver boolean;
begin
  select * into a from public.cvr_applications where id = p_id;
  if not found or not public.cvr_can_use() then return null; end if;
  v_owner := a.submitted_by_user_id = auth.uid();
  v_approver := public.cvr_is_approver_for(a.party_type);
  if not (public.cvr_is_superadmin() or v_approver or v_owner) then return null; end if;
  return to_jsonb(a) || jsonb_build_object(
    'submitted_by_name', (select p.name from public.profiles p where p.id = a.submitted_by_user_id),
    'submitted_by_employee_id', (select p.employee_id from public.profiles p where p.id = a.submitted_by_user_id),
    'actions', case when a.party_type = 'Vendor' then public.vr_actions(a.status, a.current_level) else public.cvr_actions(a.status, a.current_level) end,
    'can_edit', public.cvr_is_superadmin() or v_approver or v_owner,
    'can_delete', a.status in ('Draft', 'New', 'Disapproved') and (public.cvr_is_superadmin() or v_owner)
  );
end;
$$;

-- ── save (draft or submit) ──────────────────────────────────────────
-- p holds the form columns. p_status is 'Draft' or 'Submitted'. Returns { id, appNumber, mailId }.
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
      v_layers := public.cvr_accounts_layers();
      if cardinality(v_layers) = 0 then v_missing := v_missing || 'Accounts'; end if;
      if not exists (select public.cvr_step_users('C-MIS-L1')) then v_missing := v_missing || 'MIS level 1'; end if;
      if not exists (select public.cvr_step_users('C-VP')) then v_missing := v_missing || 'VP'; end if;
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

  -- Submitted: mail the requester's manager and the first Accounts layer.
  if p_status = 'Submitted' then
    v_mail := public.cvr_queue_mail(
      v_id,
      (case when v_vendor then array(select public.vr_step_users('V-ACC', cur.current_level))
            else array(select public.cvr_step_users('C-ACC-L1', cur.current_level)) end)
        || public.cvr_manager_of(cur.submitted_by_user_id),
      format('[Action Required] %s %s submitted', v_label, cur.app_number),
      format(E'Dear Approver,\n\nA new %s %s has been submitted by %s and is pending your review.\n\nParty Name: %s\nParty Type: %s\n\nPlease login to the portal to review.\n\n— Duroply Portal',
             v_label, cur.app_number, coalesce((select p.name from public.profiles p where p.id = auth.uid()), ''), coalesce(cur.party_name, '—'), coalesce(cur.party_type, '—'))
    );
  end if;
  return jsonb_build_object('id', v_id, 'appNumber', cur.app_number, 'mailId', v_mail);
end;
$$;

-- ── vendor approve / disapprove / complete ──────────────────────────
-- Called by cvr_decide for a Vendor record. p_code is the Vendor Code on complete.
create or replace function public.vr_decide(p_id bigint, p_action text, p_remark text default null, p_code text default null)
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
  v_code text := upper(btrim(coalesce(p_code, '')));
  v_remark text := nullif(btrim(coalesce(p_remark, '')), '');
  v_mail uuid;
  s record;
begin
  select * into a from public.cvr_applications where id = p_id for update;
  if not found or a.party_type <> 'Vendor' then raise exception 'Record not found'; end if;
  acts := public.vr_actions(a.status, a.current_level);
  if not coalesce((acts->>p_action)::boolean, false) then
    raise exception 'You cannot do this for this request at its current stage.';
  end if;
  v_type := acts->>'type';

  if p_action = 'disapprove' then
    update public.cvr_applications set status = 'Draft', accounts_remarks = coalesce(v_remark, accounts_remarks), updated_by_user_id = auth.uid()
    where id = p_id;
    v_mail := public.cvr_queue_mail(p_id,
      (case when v_type = 'V-EDP' then array(select public.vr_step_users('V-ACC')) else array[]::uuid[] end) || a.submitted_by_user_id,
      format('[Returned] Vendor Requisition %s disapproved by %s', a.app_number, case when v_type = 'V-EDP' then 'EDP' else 'Accounts' end),
      format(E'Dear All,\n\nVendor Requisition %s (%s) has been disapproved%s.\n\nThe request has been returned to Draft for revision.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), coalesce(' with remark: ' || v_remark, '')));
    return jsonb_build_object('status', 'Draft', 'mailId', v_mail);
  end if;

  if p_action = 'complete' then
    if v_code = '' then raise exception 'Please enter the Vendor Code before marking Complete'; end if;
    if length(v_code) > 30 then raise exception 'Vendor Code must be at most 30 characters'; end if;
    update public.cvr_applications set status = 'Complete', vendor_code = v_code, edp_completed_by = auth.uid(), edp_completed_at = now(),
      updated_by_user_id = auth.uid()
    where id = p_id;
    v_mail := public.cvr_queue_mail(p_id, array[a.submitted_by_user_id, a.accounts_approved_by],
      format('Vendor Requisition %s is now Complete', a.app_number),
      format(E'Dear All,\n\nVendor Requisition %s (%s) has been marked Complete by EDP.\n\nAssigned Vendor Code: %s\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_code));
    return jsonb_build_object('status', 'Complete', 'mailId', v_mail);
  end if;

  -- approve (Accounts). A layer that is not the last passes the record to the next one.
  v_layers := public.vr_accounts_layers();
  select * into s from public.vr_step(a.status, a.current_level);
  v_done := coalesce(s.layer, v_layers[1]);
  select min(l) into v_next from unnest(v_layers) l where l > v_done;
  if v_next is not null then
    update public.cvr_applications set status = 'Accounts L' || v_done || ' Approved', current_level = v_next, updated_by_user_id = auth.uid()
    where id = p_id;
    v_mail := public.cvr_queue_mail(p_id, array(select public.vr_step_users('V-ACC', v_next)),
      format('[Action Required] Vendor Requisition %s approved at Accounts level %s', a.app_number, v_done),
      format(E'Dear Approver,\n\nVendor Requisition %s (%s) has been approved at Accounts level %s and is now pending your review at level %s.\n\nPlease login to the portal to review.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_done, v_next));
    return jsonb_build_object('status', 'Accounts L' || v_done || ' Approved', 'mailId', v_mail);
  end if;

  update public.cvr_applications set status = 'ACC-L1 Approved', accounts_approved_by = auth.uid(), accounts_approved_at = now(),
    accounts_remarks = coalesce(v_remark, accounts_remarks), updated_by_user_id = auth.uid()
  where id = p_id;
  v_mail := public.cvr_queue_mail(p_id, array(select public.vr_step_users('V-EDP')) || a.submitted_by_user_id,
    format('[Action Required] Vendor Requisition %s approved by Accounts', a.app_number),
    format(E'Dear All,\n\nVendor Requisition %s (%s) has been approved by Accounts and is now pending Vendor Code entry.\n\nPlease login to the portal to complete.\n\n— Duroply Portal',
           a.app_number, coalesce(a.party_name, '—')));
  return jsonb_build_object('status', 'ACC-L1 Approved', 'mailId', v_mail);
end;
$$;

-- cvr_decide hands Vendor records to vr_decide; the customer flow below it is unchanged.
create or replace function public.cvr_decide(p_id bigint, p_action text, p_remark text default null, p_erp_code text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  a public.cvr_applications;
  acts jsonb;
  v_type text;
  v_status text;
  v_layers integer[];
  v_done integer;
  v_next integer;
  v_erp text := upper(btrim(coalesce(p_erp_code, '')));
  v_remark text := nullif(btrim(coalesce(p_remark, '')), '');
  v_mail uuid;
  v_ids uuid[];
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

  if p_action = 'disapprove' then
    update public.cvr_applications set status = 'Draft', accounts_remarks = coalesce(v_remark, accounts_remarks), updated_by_user_id = auth.uid()
    where id = p_id;
    v_ids := array(
      select public.cvr_step_users(t) from unnest(case v_type
        when 'C-MIS-L1' then array['C-ACC-L1']
        when 'C-VP' then array['C-ACC-L1', 'C-MIS-L1']
        when 'C-MIS-L2' then array['C-ACC-L1', 'C-MIS-L1', 'C-VP']
        when 'C-MIS-L3' then array['C-ACC-L1', 'C-MIS-L1', 'C-VP', 'C-MIS-L2']
        when 'C-EDP-L1' then array['C-ACC-L1', 'C-MIS-L1', 'C-VP', 'C-MIS-L2', 'C-MIS-L3']
        else array[]::text[] end) t
    ) || a.submitted_by_user_id;
    v_mail := public.cvr_queue_mail(p_id, v_ids,
      format('[Returned] CVR %s disapproved by %s', a.app_number, v_type),
      format(E'Dear All,\n\nRequisition %s (%s) has been disapproved by %s%s.\n\nThe request has been returned to Draft for revision.\n\n— Duroply Portal',
             a.app_number, coalesce(a.party_name, '—'), v_type, coalesce(' with remark: ' || v_remark, '')));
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
      format('CVR %s is now Complete', a.app_number),
      format(E'Dear All,\n\nRequisition %s (%s) has been marked as Complete by EDP.\n\n— Duroply Portal', a.app_number, coalesce(a.party_name, '—')));
    return jsonb_build_object('status', 'Complete', 'mailId', v_mail);
  end if;

  -- approve
  v_status := case v_type
    when 'C-ACC-L1' then 'ACC-L1 Approved'
    when 'C-MIS-L1' then 'MIS-L1 Approved'
    when 'C-VP' then 'VP Approved'
    when 'C-MIS-L2' then 'MIS-L2 Approved'
    when 'C-MIS-L3' then 'MIS-L3 Approved'
  end;
  if v_status is null then raise exception 'Unknown approval type'; end if;

  if v_type = 'C-ACC-L1' then
    -- Accounts may have several layers: a layer that is not the last passes the record to the next one.
    v_layers := public.cvr_accounts_layers();
    select * into s from public.cvr_step(a.status, a.current_level);
    v_done := coalesce(s.layer, v_layers[1]);
    select min(l) into v_next from unnest(v_layers) l where l > v_done;
    if v_next is not null then
      update public.cvr_applications set status = 'Accounts L' || v_done || ' Approved', current_level = v_next, updated_by_user_id = auth.uid()
      where id = p_id;
      v_mail := public.cvr_queue_mail(p_id, array(select public.cvr_step_users('C-ACC-L1', v_next)),
        format('[Action Required] CVR %s approved at Accounts level %s', a.app_number, v_done),
        format(E'Dear Approver,\n\nRequisition %s (%s) has been approved at Accounts level %s and is now pending your review at level %s.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
               a.app_number, coalesce(a.party_name, '—'), v_done, v_next));
      return jsonb_build_object('status', 'Accounts L' || v_done || ' Approved', 'mailId', v_mail);
    end if;
    update public.cvr_applications set status = v_status, accounts_approved_by = auth.uid(), accounts_approved_at = now(), updated_by_user_id = auth.uid()
    where id = p_id;
  else
    update public.cvr_applications set status = v_status, updated_by_user_id = auth.uid() where id = p_id;
  end if;

  v_ids := array(
    select public.cvr_step_users(t) from unnest(case v_type
      when 'C-ACC-L1' then array['C-MIS-L1']
      when 'C-MIS-L1' then array['C-VP']
      when 'C-VP' then array['C-MIS-L2', 'C-EDP-L1']
      when 'C-MIS-L2' then array['C-MIS-L3', 'C-EDP-L1']
      when 'C-MIS-L3' then array['C-EDP-L1']
      else array[]::text[] end) t
  );
  v_mail := public.cvr_queue_mail(p_id, v_ids,
    format('[Action Required] CVR %s approved by %s', a.app_number, v_type),
    format(E'Dear Approver,\n\nRequisition %s (%s) has been approved by %s and is now pending your review.\n\nPlease login to the portal to act.\n\n— Duroply Portal',
           a.app_number, coalesce(a.party_name, '—'), v_type));
  return jsonb_build_object('status', v_status, 'mailId', v_mail);
end;
$$;

-- ── approvers (Super Admin), now per app ────────────────────────────
-- p_app_key: 'customer_requisition' or 'vendor_requisition'.
drop function if exists public.cvr_routing_list();
create or replace function public.cvr_routing_list(p_app_key text default 'customer_requisition')
returns table (id bigint, role_type text, level integer, status text, user_id uuid, name text, employee_id text, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
  select r.id, r.role_type, r.level, r.status, r.user_id, p.name, p.employee_id, r.created_at
  from public.app_approval_routing r
  join public.profiles p on p.id = r.user_id
  where public.cvr_is_superadmin() and r.app_key = p_app_key and p_app_key in ('customer_requisition', 'vendor_requisition')
    and r.branch_id is null
  order by case r.role_type when 'Accounts' then 1 when 'MIS' then 2 when 'VP' then 3 when 'EDP' then 4 else 5 end, r.level, p.name
$$;

drop function if exists public.cvr_routing_add(uuid, text, integer);
create or replace function public.cvr_routing_add(p_user uuid, p_role text, p_level integer, p_app_key text default 'customer_requisition')
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change approvers.'; end if;
  if p_app_key = 'customer_requisition' then
    if p_role not in ('Accounts', 'MIS', 'VP', 'EDP') then raise exception 'Unknown department.'; end if;
  elsif p_app_key = 'vendor_requisition' then
    if p_role not in ('Accounts', 'EDP') then raise exception 'Vendor Requisition has Accounts and EDP approvers only.'; end if;
  else
    raise exception 'Unknown requisition.';
  end if;
  if p_level is null or p_level < 0 or (p_role = 'MIS' and p_level > 3) or (p_role = 'EDP' and p_level <> 0) then raise exception 'Invalid level.'; end if;
  if not exists (select 1 from public.profiles p where p.id = p_user and p.status = 'ACTIVE') then raise exception 'Pick an active employee.'; end if;
  insert into public.app_approval_routing (app_key, role_type, user_id, level, status)
  values (p_app_key, p_role, p_user, p_level, 'Active')
  on conflict (app_key, role_type, user_id, level, coalesce(branch_id, -1)) do update set status = 'Active';
end;
$$;

create or replace function public.cvr_routing_set_status(p_id bigint, p_status text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change approvers.'; end if;
  if p_status not in ('Active', 'Inactive') then raise exception 'Unknown status.'; end if;
  update public.app_approval_routing set status = p_status where id = p_id and app_key in ('customer_requisition', 'vendor_requisition');
end;
$$;

create or replace function public.cvr_routing_remove(p_id bigint)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.cvr_is_superadmin() then raise exception 'Only the Super Admin can change approvers.'; end if;
  delete from public.app_approval_routing where id = p_id and app_key in ('customer_requisition', 'vendor_requisition');
end;
$$;

-- ── grants ──────────────────────────────────────────────────────────
do $$
declare
  f text;
begin
  foreach f in array array[
    'vr_routing()', 'vr_is_approver(uuid)', 'vr_accounts_layers()', 'vr_step_users(text, integer)', 'vr_step(text, integer)',
    'vr_actions(text, integer, uuid)', 'vr_approval_type(uuid)', 'vr_decide(bigint, text, text, text)',
    'cvr_is_approver_for(text, uuid)', 'cvr_can_use()', 'cvr_access()', 'cvr_list(text)', 'cvr_get(bigint)',
    'cvr_save(bigint, jsonb, text)', 'cvr_decide(bigint, text, text, text)',
    'cvr_routing_list(text)', 'cvr_routing_add(uuid, text, integer, text)', 'cvr_routing_set_status(bigint, text)', 'cvr_routing_remove(bigint)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
  end loop;
  -- Internal helpers stay closed; the screen calls only these.
  foreach f in array array[
    'cvr_access()', 'cvr_list(text)', 'cvr_get(bigint)', 'cvr_save(bigint, jsonb, text)', 'cvr_decide(bigint, text, text, text)',
    'cvr_routing_list(text)', 'cvr_routing_add(uuid, text, integer, text)', 'cvr_routing_set_status(bigint, text)', 'cvr_routing_remove(bigint)'
  ] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end;
$$;

notify pgrst, 'reload schema';

-- Check: both lists answer, and the vendor flow helpers exist.
select proname from pg_proc where proname in ('vr_routing', 'vr_step', 'vr_actions', 'vr_decide', 'cvr_list', 'cvr_routing_list') order by 1;
