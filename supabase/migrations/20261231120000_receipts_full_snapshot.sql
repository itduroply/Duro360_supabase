-- Permanent fix for duplicate rows in dealer_receipts.
--
-- Cause: App Launcher reloads "DUROPLY".receipts every day and gives every
-- line a new id. sync_receipts() (20261017130000) fetched only rows changed
-- since its watermark and upserted them on src_id, so each reload added a
-- full new copy and the old copies stayed (76,675 rows, 13,789 unique on
-- 31 Dec 2026). reconcile_receipts() (20261230120000) deleted old copies
-- afterwards, but dealers still saw double counts between a reload and the
-- next clean-up.
--
-- Fix: treat receipts as a daily snapshot, the same way sync_outstanding()
-- already treats customer_outstanding. Each run:
--   1. asks App Launcher for its row count and highest id (one cheap GET);
--   2. if both match this copy, does nothing;
--   3. otherwise deletes this copy and reloads all rows, in one transaction.
-- Readers keep seeing the old rows until the transaction commits, so a dealer
-- never sees two copies or a half-loaded copy. If App Launcher is empty, or
-- the row count changes while we read (it was reloading), the run fails and
-- the previous copy stays; the next run 15 minutes later tries again.
--
-- This also closes the old gaps: rows deleted in App Launcher now drop out,
-- and rows with a null updated_at are now copied.
--
-- reconcile_receipts() is no longer needed: its cron job and function are
-- dropped below.
--
-- App Launcher is READ-ONLY for this portal: GET only.
-- Run once by hand and check:
--   select public.sync_receipts();
--   select * from public.sync_log where job = 'receipts' order by id desc limit 3;

select cron.unschedule('reconcile-receipts')
where exists (select 1 from cron.job where jobname = 'reconcile-receipts');

drop function if exists public.reconcile_receipts(integer);

create or replace function public.sync_receipts(max_pages integer default 50)
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  page_size constant integer := 1000;
  base_url text;
  api_key text;
  auth_headers extensions.http_header[];
  log_id bigint;
  content_range text;
  src_count integer;
  src_max_id bigint;
  last_id bigint := 0;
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

    auth_headers := array[
      http_header('apikey', api_key),
      http_header('Authorization', 'Bearer ' || api_key),
      http_header('Accept-Profile', 'DUROPLY')
    ];

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    -- Cheap check first: row count and highest id. Both change on every
    -- App Launcher reload. GET only.
    select * into resp from http((
      'GET',
      base_url || '/rest/v1/receipts?select=id&order=id.desc&limit=1',
      auth_headers || http_header('Prefer', 'count=exact'),
      null,
      null
    )::http_request);

    if resp.status not in (200, 206) then
      raise exception 'App Launcher HTTP %: %', resp.status, left(resp.content, 500);
    end if;

    select h.value into content_range from unnest(resp.headers) as h (field, value) where lower(h.field) = 'content-range';
    src_count := nullif(split_part(content_range, '/', 2), '*')::integer;
    src_max_id := (resp.content::jsonb -> 0 ->> 'id')::bigint;

    -- An empty source is most likely App Launcher in the middle of a reload;
    -- keep the copy we have rather than wiping it.
    if src_count is null or src_count = 0 then
      raise exception 'App Launcher receipts is empty or count missing (Content-Range: %)', content_range;
    end if;

    if src_max_id = (select max(src_id) from dealer_receipts)
       and src_count = (select count(*) from dealer_receipts) then
      update sync_log set status = 'OK', finished_at = now(), rows_received = 0 where id = log_id;
      return 0;
    end if;

    -- Readers keep seeing the old rows until this transaction commits.
    delete from dealer_receipts;

    for page in 1..max_pages loop
      url := base_url || '/rest/v1/receipts'
        || '?select=*'
        || '&order=id.asc'
        || '&id=gt.' || last_id
        || '&limit=' || page_size;

      -- GET only: this function must never write to App Launcher.
      select * into resp from http(('GET', url, auth_headers, null, null)::http_request);

      if resp.status <> 200 then
        raise exception 'App Launcher HTTP %: %', resp.status, left(resp.content, 500);
      end if;

      batch := resp.content::jsonb;
      n := jsonb_array_length(batch);
      exit when n = 0;

      insert into dealer_receipts (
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
      );

      total := total + n;
      last_id := (batch -> (n - 1) ->> 'id')::bigint;
      exit when n < page_size;
    end loop;

    -- A short or mixed copy means App Launcher reloaded while we read, or
    -- max_pages was too low. Fail so the previous copy is kept.
    if total <> src_count then
      raise exception 'Received % rows, App Launcher reported %', total, src_count;
    end if;

    update sync_log set status = 'OK', finished_at = now(), rows_received = total where id = log_id;
    return total;
  exception when others then
    -- The delete and inserts above roll back; the log row stays.
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$$;

-- security definer reads Vault: only the database owner (pg_cron) may run it.
revoke all on function public.sync_receipts(integer) from public, anon, authenticated;

-- The old one-argument signature had default 20; create or replace keeps
-- the same signature, so the existing cron job 'sync-receipts'
-- (11,26,41,56 * * * *) keeps working unchanged.

-- The watermark index is no longer used.
drop index if exists public.dealer_receipts_watermark_idx;
