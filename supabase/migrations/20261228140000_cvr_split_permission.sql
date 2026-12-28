-- Customer/Vendor Requisition: Customer and Vendor are given separately in Users.
--   cvrCustomer  opens Customer Requisition
--   cvrVendor    opens Vendor Requisition
-- The old key 'customerRequisition' (both pages) still works, and is changed below into the
-- two new keys for everyone who has it. Approvers of a type and the Super Admin keep access as before.
-- Needs 20261228130000_cvr_get_trail.sql first. Run once in the Supabase SQL editor. Safe to run again.
-- Also deploy the manage-users Edge Function, so Users can save the two new keys.

-- May this person use the pages of one party type ('Customer' or 'Vendor')?
create or replace function public.cvr_can_use_type(p_party_type text)
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.cvr_is_superadmin()
      or public.cvr_is_approver_for(coalesce(p_party_type, 'Customer'))
      or exists (
        select 1 from public.profiles p
        where p.id = auth.uid() and p.status = 'ACTIVE'
          and (p.permissions ? 'customerRequisition'
               or p.permissions ? (case when p_party_type = 'Vendor' then 'cvrVendor' else 'cvrCustomer' end))
      )
$$;

-- Either page is enough to use the module.
create or replace function public.cvr_can_use()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.cvr_is_superadmin()
      or public.cvr_is_approver()
      or public.vr_is_approver()
      or exists (select 1 from public.profiles p where p.id = auth.uid() and p.status = 'ACTIVE'
                 and p.permissions ?| array['customerRequisition', 'cvrCustomer', 'cvrVendor'])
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
    'canCustomer', public.cvr_can_use_type('Customer'),
    'canVendor', public.cvr_can_use_type('Vendor'),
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


-- ── list: only a type this person may use ───────────────────────────
create or replace function public.cvr_list(p_party_type text default 'Customer')
returns table (id bigint, app_number text, party_name text, party_type text, category text, zone text,
               created_at timestamptz, status text, submitted_by_user_id uuid, vendor_group text, billing_city text, vendor_code text)
language sql stable security definer set search_path = public
as $$
  select a.id, a.app_number, a.party_name, a.party_type, a.category, a.zone, a.created_at, a.status, a.submitted_by_user_id,
         a.vendor_group, a.billing_city, a.vendor_code
  from public.cvr_applications a
  where public.cvr_can_use_type(coalesce(p_party_type, 'Customer'))
    and a.party_type = coalesce(p_party_type, 'Customer')
    and (public.cvr_is_superadmin() or public.cvr_is_approver_for(a.party_type) or a.submitted_by_user_id = auth.uid())
  order by a.created_at desc
$$;


-- ── read: only a type this person may use ───────────────────────────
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
  if not found or not public.cvr_can_use_type(a.party_type) then return null; end if;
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


-- ── save: only a type this person may use ───────────────────────────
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
  if not public.cvr_can_use_type(v.party_type) then raise exception 'You have not been given access to %.', v_label; end if;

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


-- ── old key -> the two new keys ─────────────────────────────────────
update public.profiles p
set permissions = (
  select coalesce(jsonb_agg(distinct x), '[]'::jsonb)
  from jsonb_array_elements_text((p.permissions - 'customerRequisition') || '["cvrCustomer", "cvrVendor"]'::jsonb) x
)
where p.permissions ? 'customerRequisition';

revoke all on function public.cvr_can_use_type(text) from public, anon;

notify pgrst, 'reload schema';

-- Check: nobody has the old key now; count of people per new key.
select k, count(*) from public.profiles, jsonb_array_elements_text(permissions) k
where k in ('customerRequisition', 'cvrCustomer', 'cvrVendor') group by k order by k;
