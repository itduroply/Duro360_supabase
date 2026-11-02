-- Copy of the App Launcher "DUROPLY".sales_data table (sales of closed
-- financial years), kept in a slim form. dealer_sales holds only the open
-- financial year, so "business of last year" is read from here.
-- Same rules as sync_sales: App Launcher is READ-ONLY, GET only, keys in Vault.
-- Closed years do not change, so the sync runs once a day and pages by id.
-- Only 2024-2025 and later are copied. Run once by hand to load it:
--   select public.sync_sales_history(300);
--   select * from public.sync_log order by id desc limit 5;

create table public.dealer_sales_history (
  src_id bigint primary key,
  financial_year text not null,
  document_type text,
  document_number text,
  document_date date,
  customer_code text,
  basic_amount numeric(18, 3),
  tax_amount numeric(18, 3),
  net_amount numeric(18, 3),
  synced_at timestamptz not null default now()
);

create index dealer_sales_history_customer_idx on public.dealer_sales_history (customer_code, document_date);
create index dealer_sales_history_year_idx on public.dealer_sales_history (financial_year);

alter table public.dealer_sales_history enable row level security;

create function public.sync_sales_history(max_pages integer default 20)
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
  last_id bigint;
  resp extensions.http_response;
  batch jsonb;
  n integer;
  total integer := 0;
begin
  if not pg_try_advisory_xact_lock(hashtext('public.sync_sales_history')) then
    return 0;
  end if;

  insert into sync_log (job) values ('sales_history') returning id into log_id;

  begin
    select decrypted_secret into base_url from vault.decrypted_secrets where name = 'app_launcher_url';
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'app_launcher_service_key';
    if base_url is null or api_key is null then
      raise exception 'Vault secrets app_launcher_url / app_launcher_service_key are not set';
    end if;

    select coalesce(max(src_id), 0) into last_id from dealer_sales_history;

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    for page in 1..max_pages loop
      -- GET only: this function must never write to App Launcher.
      select * into resp from http((
        'GET',
        base_url || '/rest/v1/sales_data'
          || '?select=id,financial_year,document_type,document_number,document_date,customer_code,basic_amount,tax_amount,net_amount'
          || '&financial_year=gte.2024-2025'
          || '&id=gt.' || last_id
          || '&order=id.asc&limit=' || page_size,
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

      insert into dealer_sales_history as d (
        src_id, financial_year, document_type, document_number, document_date, customer_code,
        basic_amount, tax_amount, net_amount, synced_at
      )
      select r.id, r.financial_year, r.document_type, r.document_number, r.document_date, r.customer_code,
        r.basic_amount, r.tax_amount, r.net_amount, now()
      from jsonb_to_recordset(batch) as r (
        id bigint, financial_year text, document_type text, document_number text, document_date date,
        customer_code text, basic_amount numeric, tax_amount numeric, net_amount numeric
      )
      on conflict (src_id) do update set
        financial_year = excluded.financial_year, document_type = excluded.document_type,
        document_number = excluded.document_number, document_date = excluded.document_date,
        customer_code = excluded.customer_code, basic_amount = excluded.basic_amount,
        tax_amount = excluded.tax_amount, net_amount = excluded.net_amount, synced_at = now();

      total := total + n;
      last_id := (batch -> (n - 1) ->> 'id')::bigint;
      exit when n < page_size;
    end loop;

    update sync_log set status = 'OK', finished_at = now(), rows_received = total where id = log_id;
    return total;
  exception when others then
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$$;

revoke all on function public.sync_sales_history(integer) from public, anon, authenticated;

select cron.schedule('sync-sales-history', '40 20 * * *', $$select public.sync_sales_history(300)$$);
