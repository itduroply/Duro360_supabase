-- Duro certificates get a Lead Number. The Dealer's registration form does not
-- change. When the Duro team approves a registration, they pick the lead from the
-- IT project's lead report (the same lookup End-Customer complaints use). The
-- lead's Linked Architect, Linked Influencer and Linked Dealer are saved on the
-- certificate as plain text, as they were at approval. They show in the employee
-- portal only; the printed certificate does not carry them.
--
-- 1. it_search_leads: the lead lookup itself, with no access check. Only other
--    database functions call it; no signed-in user can call it directly.
-- 2. complaint_search_leads: now a thin wrapper on it_search_leads. Same
--    arguments, same columns, same access check as 20261217130000.
-- 3. warranty_search_leads: the same lookup for the Duro team (can_manage_warranty).
-- 4. warranty_certificates: four new text columns.
-- 5. approve_warranty_certificate: now takes the Lead Number, which is required.
--    The function looks the lead up itself and saves the three linked names from
--    the lead report. The old one-argument version is dropped, so no certificate
--    can be approved without a lead. Serial number logic is the same as before.

-- 1. Lead lookup, shared ----------------------------------------------------

create or replace function public.it_search_leads(p_query text default '', p_exact boolean default false)
returns table(lead_code text, linked_architect text, project_name text, city text, linked_dealer text, lead_status text, linked_influencer text)
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
#variable_conflict use_column
declare
  base_url text;
  api_key text;
  q text;
  url text;
  resp extensions.http_response;
begin
  -- Keep only characters a lead code uses, so the text is safe inside the REST URL.
  q := regexp_replace(coalesce(p_query, ''), '[^A-Za-z0-9_./-]', '', 'g');
  if p_exact and q = '' then
    return;
  end if;

  select decrypted_secret into base_url from vault.decrypted_secrets where name = 'it_leads_url';
  select decrypted_secret into api_key from vault.decrypted_secrets where name = 'it_leads_service_key';
  if base_url is null or api_key is null then
    raise exception 'Lead lookup is not set up yet. Vault secrets it_leads_url / it_leads_service_key are missing.';
  end if;

  url := base_url || '/rest/v1/lead_details_reports'
    || '?select=lead_code,linked_architect,linked_influencer,project_name,city,linked_dealer,lead_status,created_at'
    || case
         when p_exact then '&lead_code=eq.' || q
         when q <> '' then '&lead_code=ilike.*' || q || '*'
         else '&lead_code=not.is.null'
       end
    || '&order=created_at.desc.nullslast&limit=300';

  perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '10000');

  -- GET only. A new-style key (sb_secret_...) goes in the apikey header alone; the
  -- Authorization header accepts only a JWT, so it is sent only for a legacy JWT key.
  select * into resp from http((
    'GET',
    url,
    case when api_key like 'eyJ%'
      then array[http_header('apikey', api_key), http_header('Authorization', 'Bearer ' || api_key)]
      else array[http_header('apikey', api_key)]
    end,
    null,
    null
  )::http_request);

  if resp.status <> 200 then
    raise exception 'Lead lookup failed (HTTP %): %', resp.status, left(resp.content, 300);
  end if;

  return query
  with r as (
    select
      trim(x.lead_code) as lead_code,
      nullif(trim(x.linked_architect), '') as linked_architect,
      nullif(trim(x.linked_influencer), '') as linked_influencer,
      nullif(trim(x.project_name), '') as project_name,
      nullif(trim(x.city), '') as city,
      nullif(trim(x.linked_dealer), '') as linked_dealer,
      nullif(trim(x.lead_status), '') as lead_status,
      x.created_at
    from jsonb_to_recordset(resp.content::jsonb) as x (
      lead_code text, linked_architect text, linked_influencer text, project_name text, city text,
      linked_dealer text, lead_status text, created_at timestamptz
    )
    where nullif(trim(x.lead_code), '') is not null
  ),
  d as (
    -- One row per lead. Each field: the newest non-empty value.
    select
      r.lead_code,
      (array_agg(r.linked_architect  order by r.created_at desc nulls last) filter (where r.linked_architect  is not null))[1] as linked_architect,
      (array_agg(r.linked_influencer order by r.created_at desc nulls last) filter (where r.linked_influencer is not null))[1] as linked_influencer,
      (array_agg(r.project_name      order by r.created_at desc nulls last) filter (where r.project_name      is not null))[1] as project_name,
      (array_agg(r.city              order by r.created_at desc nulls last) filter (where r.city              is not null))[1] as city,
      (array_agg(r.linked_dealer     order by r.created_at desc nulls last) filter (where r.linked_dealer     is not null))[1] as linked_dealer,
      (array_agg(r.lead_status       order by r.created_at desc nulls last) filter (where r.lead_status       is not null))[1] as lead_status,
      max(r.created_at) as created_at
    from r
    group by r.lead_code
  )
  select d.lead_code, d.linked_architect, d.project_name, d.city, d.linked_dealer, d.lead_status, d.linked_influencer
  from d
  order by
    case when q <> '' and d.lead_code ilike q || '%' then 0 else 1 end,
    case when q = '' then d.created_at end desc nulls last,
    d.lead_code
  limit case when p_exact then 1 else 20 end;
end;
$function$;

-- Supabase grants execute on new functions to anon and authenticated by default.
revoke all on function public.it_search_leads(text, boolean) from public, anon, authenticated;

-- 2. Complaints: same behaviour, now on the shared lookup ---------------------

create or replace function public.complaint_search_leads(p_query text default '', p_exact boolean default false)
returns table(lead_code text, linked_architect text, project_name text, city text, linked_dealer text, lead_status text, linked_influencer text)
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;
  return query select * from public.it_search_leads(p_query, p_exact);
end;
$function$;

-- 3. Certificates: lookup for the Duro team ----------------------------------

create or replace function public.warranty_search_leads(p_query text default '', p_exact boolean default false)
returns table(lead_code text, linked_architect text, project_name text, city text, linked_dealer text, lead_status text, linked_influencer text)
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  if not public.can_manage_warranty() then
    raise exception 'You do not have access to certificates.';
  end if;
  return query select * from public.it_search_leads(p_query, p_exact);
end;
$function$;

revoke all on function public.warranty_search_leads(text, boolean) from public, anon;
grant execute on function public.warranty_search_leads(text, boolean) to authenticated;

-- 4. New columns ------------------------------------------------------------

-- Empty on certificates registered before this change.
alter table public.warranty_certificates
  add column if not exists lead_number text,
  add column if not exists linked_architect text,
  add column if not exists linked_influencer text,
  add column if not exists linked_dealer text;

-- 5. Approval: Lead Number required, linked names saved from the lead report -

drop function if exists public.approve_warranty_certificate(uuid);

create function public.approve_warranty_certificate(certificate_id uuid, lead_number text)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  prog text;
  current_status text;
  serial text;
  yr text := to_char(now() at time zone 'Asia/Kolkata', 'YYYY');
  lead_no text := nullif(trim(coalesce(lead_number, '')), '');
  lead_row record;
begin
  if not public.can_manage_warranty() then
    raise exception 'You do not have access to approve certificates.';
  end if;

  select c.program, c.status into prog, current_status
  from public.warranty_certificates c
  where c.id = certificate_id
  for update;

  if current_status is null then
    raise exception 'Certificate not found.';
  end if;
  if current_status <> 'PENDING' then
    raise exception 'Only a pending certificate can be approved.';
  end if;

  if lead_no is null then
    raise exception 'Select the lead number.';
  end if;
  select * into lead_row from public.it_search_leads(lead_no, true);
  if lead_row.lead_code is null then
    raise exception 'Lead % is not in the lead report. Select the lead number again.', lead_no;
  end if;

  serial := case prog
    when 'DURO_GUARANTEE' then 'DG-' || yr || '-' || lpad(nextval('public.duro_guarantee_serial_seq')::text, 6, '0')
    else 'TW-' || yr || '-' || lpad(nextval('public.tower_warranty_serial_seq')::text, 6, '0')
  end;

  update public.warranty_certificates c
  set status = 'ISSUED', serial_no = serial, reject_reason = null, reviewed_by = auth.uid(), reviewed_at = now(),
      lead_number = lead_row.lead_code,
      linked_architect = lead_row.linked_architect,
      linked_influencer = lead_row.linked_influencer,
      linked_dealer = lead_row.linked_dealer
  where c.id = certificate_id;

  return serial;
end;
$function$;

revoke all on function public.approve_warranty_certificate(uuid, text) from public, anon;
grant execute on function public.approve_warranty_certificate(uuid, text) to authenticated;
