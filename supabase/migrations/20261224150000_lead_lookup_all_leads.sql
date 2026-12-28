-- Lead lookup: return every matching lead, not only 20.
--
-- Before (20261224120000_warranty_lead_number.sql), it_search_leads read at most
-- 300 rows from the lead report and returned at most 20 leads. Now it reads the
-- report page by page (1000 rows a page, because the IT project's API caps one
-- request at 1000 rows) until a page comes back short, and returns every lead.
-- An exact lookup still returns one lead.
--
-- it_search_leads is shared, so the Lead Number lists in both the complaint form
-- and certificate approval now show all leads. Same arguments, columns, sort,
-- URL, headers and access as before; complaint_search_leads and
-- warranty_search_leads do not change.

create or replace function public.it_search_leads(p_query text default '', p_exact boolean default false)
returns table(lead_code text, linked_architect text, project_name text, city text, linked_dealer text, lead_status text, linked_influencer text)
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
#variable_conflict use_column
declare
  page_size constant integer := 1000;
  max_pages constant integer := 200;  -- stop after 200,000 rows, so a bad response cannot loop forever
  base_url text;
  api_key text;
  q text;
  url text;
  resp extensions.http_response;
  page jsonb;
  all_rows jsonb := '[]'::jsonb;
  page_no integer := 0;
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
    -- lead_code breaks ties, so rows keep their place between pages when created_at is equal.
    || '&order=created_at.desc.nullslast,lead_code.asc';

  perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '10000');

  loop
    -- GET only. A new-style key (sb_secret_...) goes in the apikey header alone; the
    -- Authorization header accepts only a JWT, so it is sent only for a legacy JWT key.
    select * into resp from http((
      'GET',
      url || '&limit=' || page_size || '&offset=' || (page_no * page_size),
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

    page := resp.content::jsonb;
    all_rows := all_rows || page;
    page_no := page_no + 1;
    exit when jsonb_array_length(page) < page_size or page_no >= max_pages;
  end loop;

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
    from jsonb_to_recordset(all_rows) as x (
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
  limit case when p_exact then 1 end;  -- null = no limit
end;
$function$;

revoke all on function public.it_search_leads(text, boolean) from public, anon, authenticated;
