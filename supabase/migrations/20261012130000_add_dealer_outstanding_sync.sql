-- Copy of App Launcher's "DUROPLY".customer_outstanding (open items per
-- customer: invoices, receipts, ... with the balance still due), kept up to
-- date by public.sync_outstanding() every 15 minutes (pg_cron). The Dealer
-- Portal reads this copy, never App Launcher directly.
--
-- App Launcher is READ-ONLY for this portal: sync_outstanding() only sends GET.
--
-- Unlike sales, customer_outstanding is a daily snapshot: App Launcher
-- reloads the whole table (new ids, one as_on_date), and paid items drop out.
-- So each run replaces this copy in full instead of fetching changed rows.
--
-- Needs 20261012120000_add_dealer_sales_sync.sql first (http extension,
-- sync_log, and the same Vault secrets app_launcher_url /
-- app_launcher_service_key). Run once by hand and check the result:
--   select public.sync_outstanding();
--   select * from public.sync_log where job = 'outstanding' order by id desc limit 5;

-- App Launcher may send dates as 'MM/DD/YYYY' text or as ISO dates, and
-- amounts as text; these accept either.
create function public.launcher_date(v text)
returns date
language sql
immutable
as $$
  select case
    when nullif(trim(v), '') is null then null
    when trim(v) ~ '^\d{2}/\d{2}/\d{4}' then to_date(left(trim(v), 10), 'MM/DD/YYYY')
    else left(trim(v), 10)::date
  end
$$;

create function public.launcher_number(v text)
returns numeric
language sql
immutable
as $$
  select nullif(replace(trim(v), ',', ''), '')::numeric
$$;

revoke all on function public.launcher_date(text) from public, anon, authenticated;
revoke all on function public.launcher_number(text) from public, anon, authenticated;

-- One row per open item. src_id is App Launcher's customer_outstanding.id;
-- it changes on every App Launcher reload.
create table public.dealer_outstanding (
  src_id bigint primary key,
  row_no integer,
  branch text,
  customer_code text,
  customer_name text,
  doc_type text,
  doc_no text,
  document_date date,
  due_date date,
  -- Rupees. Negative for credits (e.g. receipts not yet set against an invoice).
  balance_due numeric(18, 3),
  selling_branch text,
  credit_limit numeric(18, 3),
  credit_days integer,
  as_on_date date,
  synced_at timestamptz not null default now()
);

create index dealer_outstanding_customer_idx on public.dealer_outstanding (customer_code, due_date);

alter table public.dealer_outstanding enable row level security;

create policy "dealer_outstanding_select_own"
  on public.dealer_outstanding for select
  to authenticated
  using (customer_code = public.current_dealer_code());

grant select on public.dealer_outstanding to authenticated;

-- Replaces dealer_outstanding with App Launcher's current snapshot. Pages
-- through by id, 1000 rows per request, up to max_pages. Returns rows
-- received, 0 if App Launcher has not reloaded since the last run, or -1 if
-- the run failed (see sync_log.error). On failure the previous copy stays.
--
-- Known gap: an in-place edit of a single App Launcher row (same id, same
-- row count) is not picked up until App Launcher's next full reload.
create function public.sync_outstanding(max_pages integer default 200)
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
  if not pg_try_advisory_xact_lock(hashtext('public.sync_outstanding')) then
    return 0;
  end if;

  insert into sync_log (job) values ('outstanding') returning id into log_id;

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

    -- Cheap check first: the highest id and the row count. Both change on
    -- every App Launcher reload. GET only.
    select * into resp from http((
      'GET',
      base_url || '/rest/v1/customer_outstanding?select=id&order=id.desc&limit=1',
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
      raise exception 'App Launcher customer_outstanding is empty or count missing (Content-Range: %)', content_range;
    end if;

    if src_max_id = (select max(src_id) from dealer_outstanding)
       and src_count = (select count(*) from dealer_outstanding) then
      update sync_log set status = 'OK', finished_at = now(), rows_received = 0 where id = log_id;
      return 0;
    end if;

    -- Readers keep seeing the old rows until this transaction commits.
    delete from dealer_outstanding;

    for page in 1..max_pages loop
      url := base_url || '/rest/v1/customer_outstanding'
        || '?select=id,row_no,branch,customer_code,customer_name,doc_type,doc_no,document_date,due_date,balance_due,selling_branch,credit_limit,credit_days,as_on_date'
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

      insert into dealer_outstanding (
        src_id, row_no, branch, customer_code, customer_name, doc_type, doc_no,
        document_date, due_date, balance_due, selling_branch, credit_limit, credit_days, as_on_date
      )
      select
        (r ->> 'id')::bigint,
        launcher_number(r ->> 'row_no')::integer,
        r ->> 'branch',
        r ->> 'customer_code',
        r ->> 'customer_name',
        r ->> 'doc_type',
        r ->> 'doc_no',
        launcher_date(r ->> 'document_date'),
        launcher_date(r ->> 'due_date'),
        launcher_number(r ->> 'balance_due'),
        r ->> 'selling_branch',
        launcher_number(r ->> 'credit_limit'),
        launcher_number(r ->> 'credit_days')::integer,
        launcher_date(r ->> 'as_on_date')
      from jsonb_array_elements(batch) as r;

      total := total + n;
      last_id := (batch -> (n - 1) ->> 'id')::bigint;
      exit when n < page_size;
    end loop;

    -- A short or mixed copy means App Launcher reloaded while we read, or
    -- max_pages was too low. Fail so the previous copy is kept.
    if total <> src_count then
      raise exception 'Received % rows, App Launcher reported %', total, src_count;
    end if;
    if (select count(distinct as_on_date) from dealer_outstanding) > 1 then
      raise exception 'Rows have more than one as_on_date; App Launcher was reloading';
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
revoke all on function public.sync_outstanding(integer) from public, anon, authenticated;

-- Offset from sync-sales (*/15) so the two runs do not start together.
select cron.schedule('sync-outstanding', '7,22,37,52 * * * *', $$select public.sync_outstanding()$$);
