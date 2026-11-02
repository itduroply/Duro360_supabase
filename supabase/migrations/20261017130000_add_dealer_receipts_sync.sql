-- Copy of each Dealer's receipts from the separate "DUROPLY APP LAUNCHER"
-- Supabase project's "DUROPLY".receipts table, kept up to date by
-- public.sync_receipts() every 15 minutes (pg_cron). The Dealer Portal
-- reads this copy, never App Launcher directly.
--
-- App Launcher is READ-ONLY for this portal: sync_receipts() only sends GET.
--
-- Same pattern as sales (20261012120000_add_dealer_sales_sync.sql), which
-- must be applied first: it creates the http extension, sync_log and the
-- Vault secrets app_launcher_url / app_launcher_service_key. Run once by
-- hand and check the result:
--   select public.sync_receipts();
--   select * from public.sync_log where job = 'receipts' order by id desc limit 5;

-- One row per App Launcher receipts line. src_id is App Launcher's
-- receipts.id, so the same source row is always updated, never duplicated.
-- A receipt (voucher) can have several lines, one per document it settles.
-- Names that differ from the source:
--   receipts.id          -> src_id
--   receipts.created_at  -> src_created_at
--   receipts.updated_at  -> src_updated_at   (sync watermark)
-- dealer_receipts.synced_at is when this portal last wrote the row.
create table public.dealer_receipts (
  src_id bigint primary key,
  row_no integer,
  internal_number integer,
  voucher_number text,
  voucher_date date,
  customer_code text,
  document_number text,
  document_date date,
  document_type text,
  customer_group text,
  reference_number text,
  reference_date date,
  dimension_1_name text,
  cash_bank_book_description text,
  net_amount numeric,
  src_created_at timestamptz,
  src_updated_at timestamptz,
  synced_at timestamptz not null default now()
);

create index dealer_receipts_customer_voucher_idx on public.dealer_receipts (customer_code, voucher_number);
create index dealer_receipts_watermark_idx on public.dealer_receipts (src_updated_at, src_id);

alter table public.dealer_receipts enable row level security;

create policy "dealer_receipts_select_own"
  on public.dealer_receipts for select
  to authenticated
  using (customer_code = public.current_dealer_code());

grant select on public.dealer_receipts to authenticated;

-- Pulls App Launcher receipts rows changed since the last sync and upserts
-- them on src_id. Pages through by (updated_at, id), 1000 rows per request,
-- up to max_pages per run; a large first load finishes over several runs.
-- Returns rows received, or -1 if the run failed (see sync_log.error).
--
-- Known gaps: rows deleted in App Launcher stay here; rows whose updated_at
-- is null in App Launcher are never fetched; an edit in App Launcher only
-- reaches this copy if it also changes that row's updated_at.
create function public.sync_receipts(max_pages integer default 20)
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
  last_updated timestamptz;
  last_id bigint;
  since_text text;
  url text;
  resp extensions.http_response;
  batch jsonb;
  n integer;
  total integer := 0;
begin
  -- pg_cron can start a run while the previous one is still going.
  if not pg_try_advisory_xact_lock(hashtext('public.sync_receipts')) then
    return 0;
  end if;

  insert into sync_log (job) values ('receipts') returning id into log_id;

  begin
    select decrypted_secret into base_url from vault.decrypted_secrets where name = 'app_launcher_url';
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'app_launcher_service_key';
    if base_url is null or api_key is null then
      raise exception 'Vault secrets app_launcher_url / app_launcher_service_key are not set';
    end if;

    select src_updated_at, src_id into last_updated, last_id
    from dealer_receipts
    where src_updated_at is not null
    order by src_updated_at desc, src_id desc
    limit 1;

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    for page in 1..max_pages loop
      url := base_url || '/rest/v1/receipts'
        || '?select=*'
        || '&order=updated_at.asc,id.asc'
        || '&limit=' || page_size;
      if last_updated is null then
        url := url || '&updated_at=not.is.null';
      else
        since_text := to_char(last_updated at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
        url := url || '&or=(updated_at.gt.' || since_text
          || ',and(updated_at.eq.' || since_text || ',id.gt.' || last_id || '))';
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

      insert into dealer_receipts as d (
        src_id, row_no, internal_number, voucher_number, voucher_date, customer_code,
        document_number, document_date, document_type, customer_group, reference_number,
        reference_date, dimension_1_name, cash_bank_book_description, net_amount,
        src_created_at, src_updated_at, synced_at
      )
      select
        r.id, r.row_no, r.internal_number, r.voucher_number, r.voucher_date, r.customer_code,
        r.document_number, r.document_date, r.document_type, r.customer_group, r.reference_number,
        r.reference_date, r.dimension_1_name, r.cash_bank_book_description, r.net_amount,
        r.created_at, r.updated_at, now()
      from jsonb_to_recordset(batch) as r (
        id bigint, row_no integer, internal_number integer, voucher_number text, voucher_date date,
        customer_code text, document_number text, document_date date, document_type text,
        customer_group text, reference_number text, reference_date date, dimension_1_name text,
        cash_bank_book_description text, net_amount numeric, created_at timestamptz, updated_at timestamptz
      )
      on conflict (src_id) do update set
        row_no = excluded.row_no,
        internal_number = excluded.internal_number,
        voucher_number = excluded.voucher_number,
        voucher_date = excluded.voucher_date,
        customer_code = excluded.customer_code,
        document_number = excluded.document_number,
        document_date = excluded.document_date,
        document_type = excluded.document_type,
        customer_group = excluded.customer_group,
        reference_number = excluded.reference_number,
        reference_date = excluded.reference_date,
        dimension_1_name = excluded.dimension_1_name,
        cash_bank_book_description = excluded.cash_bank_book_description,
        net_amount = excluded.net_amount,
        src_created_at = excluded.src_created_at,
        src_updated_at = excluded.src_updated_at,
        synced_at = now();

      total := total + n;
      last_updated := (batch -> (n - 1) ->> 'updated_at')::timestamptz;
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
revoke all on function public.sync_receipts(integer) from public, anon, authenticated;

-- When the Dealer's receipts were last refreshed, for "Last updated" on the page.
create function public.dealer_receipts_last_synced()
returns timestamptz
language sql
stable
security definer
set search_path = public
as $$
  select max(finished_at) from public.sync_log where job = 'receipts' and status = 'OK'
$$;

revoke all on function public.dealer_receipts_last_synced() from public;
grant execute on function public.dealer_receipts_last_synced() to authenticated;

-- Offset from sales (0,15,30,45) and outstanding (7,22,37,52).
select cron.schedule('sync-receipts', '11,26,41,56 * * * *', $$select public.sync_receipts()$$);
