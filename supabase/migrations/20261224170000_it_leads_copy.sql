-- Lead list: read from a portal copy of the lead report, refreshed every 15 minutes.
--
-- Why: 20261224150000_lead_lookup_all_leads.sql made it_search_leads read the whole
-- lead report from the IT project on every open of the Lead Number box. Signed-in
-- users run with statement_timeout = 8s, and reading every page takes longer, so
-- the request was cancelled ("HTTP request cancelled").
--
-- Now:
-- 1. public.it_leads: one row per lead (same fields and merge rule as before: each
--    field is the newest non-empty value across the lead's rows).
-- 2. public.sync_it_leads(): reads the whole report page by page and replaces
--    it_leads in one transaction. pg_cron runs it every 15 minutes (no 8s limit
--    there). Each run is logged in sync_log (job 'it_leads'). On failure the old
--    copy stays.
-- 3. it_search_leads: the list and the typed search read it_leads (all matching
--    leads, no limit). The exact lookup, used when a certificate is approved,
--    still asks the IT project directly, so a lead made in the last 15 minutes
--    is still accepted there.
-- complaint_search_leads and warranty_search_leads do not change.

-- 1. The copy ---------------------------------------------------------------

create table if not exists public.it_leads (
  lead_code text primary key,
  linked_architect text,
  linked_influencer text,
  project_name text,
  city text,
  linked_dealer text,
  lead_status text,
  created_at timestamptz,
  synced_at timestamptz not null default now()
);

-- No policies: only the security definer functions below read or write it.
alter table public.it_leads enable row level security;
revoke all on table public.it_leads from anon, authenticated;

-- 2. Sync -------------------------------------------------------------------

create or replace function public.sync_it_leads()
returns integer
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
declare
  page_size constant integer := 1000;
  max_pages constant integer := 500;  -- stop after 500,000 rows, so a bad response cannot loop forever
  base_url text;
  api_key text;
  url text;
  resp extensions.http_response;
  page jsonb;
  all_rows jsonb := '[]'::jsonb;
  page_no integer := 0;
  raw_count integer;
  total integer;
  log_id bigint;
begin
  if not pg_try_advisory_xact_lock(hashtext('public.sync_it_leads')) then
    return 0;
  end if;

  insert into sync_log (job) values ('it_leads') returning id into log_id;

  begin
    select decrypted_secret into base_url from vault.decrypted_secrets where name = 'it_leads_url';
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'it_leads_service_key';
    if base_url is null or api_key is null then
      raise exception 'Vault secrets it_leads_url / it_leads_service_key are missing.';
    end if;

    -- lead_code breaks ties, so rows keep their place between pages when created_at is equal.
    url := base_url || '/rest/v1/lead_details_reports'
      || '?select=lead_code,linked_architect,linked_influencer,project_name,city,linked_dealer,lead_status,created_at'
      || '&lead_code=not.is.null'
      || '&order=created_at.desc.nullslast,lead_code.asc';

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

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
        raise exception 'Lead report HTTP %: %', resp.status, left(resp.content, 500);
      end if;

      page := resp.content::jsonb;
      all_rows := all_rows || page;
      page_no := page_no + 1;
      exit when jsonb_array_length(page) < page_size or page_no >= max_pages;
    end loop;

    raw_count := jsonb_array_length(all_rows);
    if raw_count = 0 then
      raise exception 'Lead report is empty';
    end if;

    delete from it_leads;

    insert into it_leads (lead_code, linked_architect, linked_influencer, project_name, city, linked_dealer, lead_status, created_at)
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
    )
    -- One row per lead. Each field: the newest non-empty value.
    select
      r.lead_code,
      (array_agg(r.linked_architect  order by r.created_at desc nulls last) filter (where r.linked_architect  is not null))[1],
      (array_agg(r.linked_influencer order by r.created_at desc nulls last) filter (where r.linked_influencer is not null))[1],
      (array_agg(r.project_name      order by r.created_at desc nulls last) filter (where r.project_name      is not null))[1],
      (array_agg(r.city              order by r.created_at desc nulls last) filter (where r.city              is not null))[1],
      (array_agg(r.linked_dealer     order by r.created_at desc nulls last) filter (where r.linked_dealer     is not null))[1],
      (array_agg(r.lead_status       order by r.created_at desc nulls last) filter (where r.lead_status       is not null))[1],
      max(r.created_at)
    from r
    group by r.lead_code;

    get diagnostics total = row_count;

    update sync_log
      set status = 'OK', finished_at = now(), rows_received = raw_count,
          error = format('leads %s from %s report rows', total, raw_count)
      where id = log_id;
    return total;
  exception when others then
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$function$;

-- security definer reads Vault: only the database owner (pg_cron) may run it.
revoke all on function public.sync_it_leads() from public, anon, authenticated;

-- 3. Lookup -----------------------------------------------------------------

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
  resp extensions.http_response;
begin
  -- Keep only characters a lead code uses, so the text is safe inside the REST URL.
  q := regexp_replace(coalesce(p_query, ''), '[^A-Za-z0-9_./-]', '', 'g');

  -- List and typed search: every matching lead from the copy.
  if not p_exact then
    return query
    select l.lead_code, l.linked_architect, l.project_name, l.city, l.linked_dealer, l.lead_status, l.linked_influencer
    from public.it_leads l
    where q = '' or l.lead_code ilike '%' || q || '%'
    order by
      case when q <> '' and l.lead_code ilike q || '%' then 0 else 1 end,
      case when q = '' then l.created_at end desc nulls last,
      l.lead_code;
    return;
  end if;

  -- Exact lookup: ask the IT project directly, so the newest lead is found too.
  if q = '' then
    return;
  end if;

  select decrypted_secret into base_url from vault.decrypted_secrets where name = 'it_leads_url';
  select decrypted_secret into api_key from vault.decrypted_secrets where name = 'it_leads_service_key';
  if base_url is null or api_key is null then
    raise exception 'Lead lookup is not set up yet. Vault secrets it_leads_url / it_leads_service_key are missing.';
  end if;

  perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '6000');

  select * into resp from http((
    'GET',
    base_url || '/rest/v1/lead_details_reports'
      || '?select=lead_code,linked_architect,linked_influencer,project_name,city,linked_dealer,lead_status,created_at'
      || '&lead_code=eq.' || q
      || '&order=created_at.desc.nullslast&limit=1000',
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
  )
  select
    r.lead_code,
    (array_agg(r.linked_architect  order by r.created_at desc nulls last) filter (where r.linked_architect  is not null))[1],
    (array_agg(r.project_name      order by r.created_at desc nulls last) filter (where r.project_name      is not null))[1],
    (array_agg(r.city              order by r.created_at desc nulls last) filter (where r.city              is not null))[1],
    (array_agg(r.linked_dealer     order by r.created_at desc nulls last) filter (where r.linked_dealer     is not null))[1],
    (array_agg(r.lead_status       order by r.created_at desc nulls last) filter (where r.lead_status       is not null))[1],
    (array_agg(r.linked_influencer order by r.created_at desc nulls last) filter (where r.linked_influencer is not null))[1]
  from r
  group by r.lead_code
  limit 1;
end;
$function$;

revoke all on function public.it_search_leads(text, boolean) from public, anon, authenticated;

-- 4. Schedule, and fill the copy now ----------------------------------------

-- Every 15 minutes, offset from the other sync jobs.
select cron.unschedule('sync-it-leads') where exists (select 1 from cron.job where jobname = 'sync-it-leads');
select cron.schedule('sync-it-leads', '3,18,33,48 * * * *', $$select public.sync_it_leads()$$);

-- First fill. Returns the number of leads, or -1 (see sync_log for the error).
select public.sync_it_leads() as leads_loaded;
