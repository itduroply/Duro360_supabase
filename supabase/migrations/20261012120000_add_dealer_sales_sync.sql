-- Copy of each Dealer's sales lines from the separate "DUROPLY APP LAUNCHER"
-- Supabase project's "DUROPLY".sales table, kept up to date by
-- public.sync_sales() every 15 minutes (pg_cron). The Dealer Portal reads
-- this copy, never App Launcher directly.
--
-- App Launcher is READ-ONLY for this portal: sync_sales() only sends GET.
--
-- Before the first sync, store App Launcher's URL and service role key in
-- Vault (Dashboard -> Project Settings -> Vault, or SQL):
--   select vault.create_secret('https://zzawutnztjfbdtvaohxm.supabase.co', 'app_launcher_url');
--   select vault.create_secret('<service role key>', 'app_launcher_service_key');
-- Then run once by hand and check the result:
--   select public.sync_sales();
--   select * from public.sync_log order by id desc limit 5;

create extension if not exists http with schema extensions;
create extension if not exists pg_cron;

-- One row per App Launcher sales LINE (item). src_id is App Launcher's
-- sales.id, so the same source row is always updated, never duplicated.
create table public.dealer_sales (
  src_id bigint primary key,
  document_type text,
  document_number text,
  document_date date,
  posting_date date,
  customer_code text,
  basic_amount numeric(18, 3),
  tax_amount numeric(18, 3),
  net_amount numeric(18, 3),
  -- App Launcher's own sales.synced_at; the sync watermark.
  src_synced_at timestamptz,
  synced_at timestamptz not null default now()
);

create index dealer_sales_customer_document_idx on public.dealer_sales (customer_code, document_number);
create index dealer_sales_watermark_idx on public.dealer_sales (src_synced_at, src_id);

alter table public.dealer_sales enable row level security;

create policy "dealer_sales_select_own"
  on public.dealer_sales for select
  to authenticated
  using (customer_code = public.current_dealer_code());

grant select on public.dealer_sales to authenticated;

-- One row per document (invoice / credit note), lines added up. security_invoker
-- makes the view use the caller's RLS on dealer_sales, so a Dealer still sees
-- only their own documents.
create view public.dealer_documents
with (security_invoker = true)
as
select
  customer_code,
  document_number,
  min(document_type) as document_type,
  min(coalesce(document_date, posting_date)) as document_date,
  sum(basic_amount) as basic_amount,
  sum(tax_amount) as tax_amount,
  sum(net_amount) as net_amount,
  count(*) as line_count
from public.dealer_sales
where document_number is not null
group by customer_code, document_number;

grant select on public.dealer_documents to authenticated;

-- One row per sync run, so a failed or stuck sync is visible. No policies:
-- read it from the SQL editor.
create table public.sync_log (
  id bigint generated always as identity primary key,
  job text not null,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  rows_received integer not null default 0,
  status text not null default 'RUNNING' check (status in ('RUNNING', 'OK', 'FAILED')),
  error text
);

alter table public.sync_log enable row level security;

-- Pulls App Launcher sales rows changed since the last sync and upserts them
-- on src_id. Pages through by (synced_at, id), 1000 rows per request, up to
-- max_pages per run; a large first load finishes over several runs.
-- Returns rows received, or -1 if the run failed (see sync_log.error).
--
-- Known gaps: rows deleted in App Launcher stay here; rows whose synced_at is
-- null in App Launcher are never fetched.
create function public.sync_sales(max_pages integer default 20)
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  page_size constant integer := 1000;
  base_url text;
  api_key text;
  log_id bigint;
  last_synced timestamptz;
  last_id bigint;
  since_text text;
  url text;
  resp extensions.http_response;
  batch jsonb;
  n integer;
  total integer := 0;
begin
  -- pg_cron can start a run while the previous one is still going.
  if not pg_try_advisory_xact_lock(hashtext('public.sync_sales')) then
    return 0;
  end if;

  insert into sync_log (job) values ('sales') returning id into log_id;

  begin
    select decrypted_secret into base_url from vault.decrypted_secrets where name = 'app_launcher_url';
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'app_launcher_service_key';
    if base_url is null or api_key is null then
      raise exception 'Vault secrets app_launcher_url / app_launcher_service_key are not set';
    end if;

    select src_synced_at, src_id into last_synced, last_id
    from dealer_sales
    where src_synced_at is not null
    order by src_synced_at desc, src_id desc
    limit 1;

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    for page in 1..max_pages loop
      url := base_url || '/rest/v1/sales'
        || '?select=id,document_type,document_number,document_date,posting_date,customer_code,basic_amount,tax_amount,net_amount,synced_at'
        || '&order=synced_at.asc,id.asc'
        || '&limit=' || page_size;
      if last_synced is null then
        url := url || '&synced_at=not.is.null';
      else
        since_text := to_char(last_synced at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
        url := url || '&or=(synced_at.gt.' || since_text
          || ',and(synced_at.eq.' || since_text || ',id.gt.' || last_id || '))';
      end if;

      -- GET only: this function must never write to App Launcher.
      select * into resp from http((
        'GET',
        url,
        array[
          http_header('apikey', api_key),
          http_header('Authorization', 'Bearer ' || api_key),
          http_header('Accept-Profile', 'DUROPLY')
        ],
        null,
        null
      )::http_request);

      if resp.status <> 200 then
        raise exception 'App Launcher HTTP %: %', resp.status, left(resp.content, 500);
      end if;

      batch := resp.content::jsonb;
      n := jsonb_array_length(batch);
      exit when n = 0;

      insert into dealer_sales as d (
        src_id, document_type, document_number, document_date, posting_date, customer_code,
        basic_amount, tax_amount, net_amount, src_synced_at, synced_at
      )
      select
        r.id, r.document_type, r.document_number, r.document_date, r.posting_date, r.customer_code,
        r.basic_amount, r.tax_amount, r.net_amount, r.synced_at, now()
      from jsonb_to_recordset(batch) as r (
        id bigint, document_type text, document_number text, document_date date, posting_date date,
        customer_code text, basic_amount numeric, tax_amount numeric, net_amount numeric, synced_at timestamptz
      )
      on conflict (src_id) do update set
        document_type = excluded.document_type,
        document_number = excluded.document_number,
        document_date = excluded.document_date,
        posting_date = excluded.posting_date,
        customer_code = excluded.customer_code,
        basic_amount = excluded.basic_amount,
        tax_amount = excluded.tax_amount,
        net_amount = excluded.net_amount,
        src_synced_at = excluded.src_synced_at,
        synced_at = now();

      total := total + n;
      last_synced := (batch -> (n - 1) ->> 'synced_at')::timestamptz;
      last_id := (batch -> (n - 1) ->> 'id')::bigint;
      exit when n < page_size;
    end loop;

    update sync_log set status = 'OK', finished_at = now(), rows_received = total where id = log_id;
    return total;
  exception when others then
    -- The upserts above roll back; the log row (inserted before this block) stays.
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$$;

-- security definer reads Vault: only the database owner (pg_cron) may run it.
revoke all on function public.sync_sales(integer) from public, anon, authenticated;

-- When the Dealer's data was last refreshed, for "Last updated" on the page.
create function public.dealer_sales_last_synced()
returns timestamptz
language sql
stable
security definer
set search_path = public
as $$
  select max(finished_at) from public.sync_log where job = 'sales' and status = 'OK'
$$;

revoke all on function public.dealer_sales_last_synced() from public;
grant execute on function public.dealer_sales_last_synced() to authenticated;

select cron.schedule('sync-sales', '*/15 * * * *', $$select public.sync_sales()$$);
