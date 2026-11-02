-- Lead Number on End-Customer complaints: a searchable list from the IT project's
-- public.lead_details_reports ("it.duroply@gmail.com's Project", ref yuqeafhejdawshsmrebn).
-- Each call reads the IT project live over its REST API. GET only: this function never
-- writes to the IT project. The complaint still saves only the lead code, in
-- complaints.lead_number.
--
-- Before first use, store the IT project's URL and service role key in Vault:
--   select vault.create_secret('https://yuqeafhejdawshsmrebn.supabase.co', 'it_leads_url');
--   select vault.create_secret('<IT project service role key>', 'it_leads_service_key');
--
-- lead_details_reports is loaded by upload sessions, so one lead code can appear more than
-- once. The newest row (created_at) for each lead code wins.

create extension if not exists http with schema extensions;

-- p_exact = false: up to 20 leads whose code contains p_query (codes that start with it first).
--                  An empty p_query returns the 20 newest leads.
-- p_exact = true:  the one lead whose code is exactly p_query (used to show a saved lead).
create or replace function public.complaint_search_leads(p_query text default '', p_exact boolean default false)
returns table (
  lead_code text,
  linked_architect text,
  project_name text,
  city text,
  linked_dealer text,
  lead_status text
)
language plpgsql
security definer
set search_path = public, extensions
as $$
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
    || '?select=lead_code,linked_architect,project_name,city,linked_dealer,lead_status,created_at'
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
  select d.lead_code, d.linked_architect, d.project_name, d.city, d.linked_dealer, d.lead_status
  from (
    select distinct on (r.lead_code) r.*
    from jsonb_to_recordset(resp.content::jsonb) as r (
      lead_code text, linked_architect text, project_name text, city text,
      linked_dealer text, lead_status text, created_at timestamptz
    )
    where nullif(trim(r.lead_code), '') is not null
    order by r.lead_code, r.created_at desc nulls last
  ) d
  order by
    case when q <> '' and d.lead_code ilike q || '%' then 0 else 1 end,
    case when q = '' then d.created_at end desc nulls last,
    d.lead_code
  limit case when p_exact then 1 else 20 end;
end;
$$;

revoke all on function public.complaint_search_leads(text, boolean) from public;
grant execute on function public.complaint_search_leads(text, boolean) to authenticated;
