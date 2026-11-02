-- Lead lookup: show the linked architect, influencer and dealer even when the
-- newest row of a lead leaves them empty.
--
-- lead_details_reports can hold more than one row per lead_code. The old version
-- kept only the newest row (distinct on lead_code, created_at desc), so a newest
-- row with an empty linked_architect hid the architect saved on an older row.
-- Now each field is the newest non-empty value across the lead's rows.
-- Everything else (access check, URL, headers, sort, limits) is unchanged.

create or replace function public.complaint_search_leads(p_query text default '', p_exact boolean default false)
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
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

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
