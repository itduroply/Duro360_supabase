

alter table public.dealer_directory
  add column if not exists row_no integer,
  add column if not exists active text,
  add column if not exists alias_name text,
  add column if not exists bp_type text,
  add column if not exists cluster text,
  add column if not exists city_type text,
  add column if not exists account_balance numeric,
  add column if not exists additional_trade_applicable text,
  add column if not exists additional_trade_from date,
  add column if not exists additional_trade_to date,
  add column if not exists additional_trade_pct numeric,
  add column if not exists apd1_applicable text,
  add column if not exists apd1_pct numeric,
  add column if not exists apd2_applicable text,
  add column if not exists apd2_pct numeric,
  add column if not exists created_at timestamptz,
  add column if not exists updated_at timestamptz,
  add column if not exists bill_to_street text,
  add column if not exists bill_to_block text,
  add column if not exists bill_to_city text,
  add column if not exists bill_to_zipcode text,
  add column if not exists bill_to_state text,
  add column if not exists term_code smallint;

create index if not exists dealer_directory_term_code_idx on public.dealer_directory (term_code);

-- Copy of App Launcher's "DUROPLY".payment_terms. days = credit days.
create table if not exists public.payment_terms (
  term_code integer primary key,
  payment_terms_desc text,
  days integer,
  synced_at timestamptz not null default now()
);

alter table public.payment_terms enable row level security;

drop policy if exists "payment_terms_select_all" on public.payment_terms;
create policy "payment_terms_select_all"
  on public.payment_terms for select
  to authenticated
  using (true);

grant select on public.payment_terms to authenticated;

-- Upserts every customer_master row into dealer_directory, then replaces
-- payment_terms. Returns customer rows received, or -1 if the run failed
-- (see sync_log.error); on failure nothing is changed.
-- Customers deleted in App Launcher are kept here (logins may point at them).
create or replace function public.sync_customer_master(max_pages integer default 50)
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
  url text;
  resp extensions.http_response;
  batch jsonb;
  n integer;
  total integer := 0;
  skipped integer := 0;
  terms integer := 0;
begin
  if not pg_try_advisory_xact_lock(hashtext('public.sync_customer_master')) then
    return 0;
  end if;

  insert into sync_log (job) values ('customer_master') returning id into log_id;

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

    -- payment_terms: small table, one request. GET only.
    select * into resp from http((
      'GET', base_url || '/rest/v1/payment_terms?select=term_code,payment_terms_desc,days&order=term_code.asc&limit=1000',
      auth_headers, null, null
    )::http_request);
    if resp.status <> 200 then
      raise exception 'App Launcher payment_terms HTTP %: %', resp.status, left(resp.content, 500);
    end if;
    batch := resp.content::jsonb;
    terms := jsonb_array_length(batch);
    -- An empty source is most likely a reload in progress: keep what we have.
    if terms = 0 then
      raise exception 'App Launcher payment_terms is empty';
    end if;

    delete from payment_terms;
    insert into payment_terms (term_code, payment_terms_desc, days)
    select launcher_number(r ->> 'term_code')::integer,
           r ->> 'payment_terms_desc',
           launcher_number(r ->> 'days')::integer
    from jsonb_array_elements(batch) as r
    where nullif(trim(r ->> 'term_code'), '') is not null;

    -- customer_master: page by offset, ordered by the primary key. GET only.
    for page in 0..(max_pages - 1) loop
      url := base_url || '/rest/v1/customer_master?select=*'
        || '&order=customer_code.asc'
        || '&offset=' || (page * page_size)
        || '&limit=' || page_size;

      select * into resp from http(('GET', url, auth_headers, null, null)::http_request);
      if resp.status <> 200 then
        raise exception 'App Launcher customer_master HTTP %: %', resp.status, left(resp.content, 500);
      end if;

      batch := resp.content::jsonb;
      n := jsonb_array_length(batch);
      exit when n = 0;

      -- customer_name is NOT NULL here: rows without a name are skipped.
      skipped := skipped + (
        select count(*) from jsonb_array_elements(batch) as r
        where nullif(trim(r ->> 'customer_code'), '') is null or nullif(trim(r ->> 'customer_name'), '') is null
      );

      insert into dealer_directory (
        customer_code, row_no, customer_name, active, alias_name, bp_type, credit_limit,
        zone, selling_branch, market_name, cluster, city_type, account_balance,
        additional_trade_applicable, additional_trade_from, additional_trade_to, additional_trade_pct,
        apd1_applicable, apd1_pct, apd2_applicable, apd2_pct, created_at, updated_at,
        bill_to_street, bill_to_block, bill_to_city, bill_to_zipcode, bill_to_state,
        email, term_code, synced_at
      )
      select
        r ->> 'customer_code',
        launcher_number(r ->> 'row_no')::integer,
        r ->> 'customer_name',
        r ->> 'active',
        r ->> 'alias_name',
        r ->> 'bp_type',
        launcher_number(r ->> 'credit_limit'),
        r ->> 'zone',
        r ->> 'selling_branch',
        r ->> 'market_name',
        r ->> 'cluster',
        r ->> 'city_type',
        launcher_number(r ->> 'account_balance'),
        r ->> 'additional_trade_applicable',
        launcher_date(r ->> 'additional_trade_from'),
        launcher_date(r ->> 'additional_trade_to'),
        launcher_number(r ->> 'additional_trade_pct'),
        r ->> 'apd1_applicable',
        launcher_number(r ->> 'apd1_pct'),
        r ->> 'apd2_applicable',
        launcher_number(r ->> 'apd2_pct'),
        nullif(r ->> 'created_at', '')::timestamptz,
        nullif(r ->> 'updated_at', '')::timestamptz,
        r ->> 'bill_to_street',
        r ->> 'bill_to_block',
        r ->> 'bill_to_city',
        r ->> 'bill_to_zipcode',
        r ->> 'bill_to_state',
        r ->> 'email',
        launcher_number(r ->> 'term_code')::smallint,
        now()
      from jsonb_array_elements(batch) as r
      where nullif(trim(r ->> 'customer_code'), '') is not null
        and nullif(trim(r ->> 'customer_name'), '') is not null
      on conflict (customer_code) do update set
        row_no = excluded.row_no,
        customer_name = excluded.customer_name,
        active = excluded.active,
        alias_name = excluded.alias_name,
        bp_type = excluded.bp_type,
        credit_limit = excluded.credit_limit,
        zone = excluded.zone,
        selling_branch = excluded.selling_branch,
        market_name = excluded.market_name,
        cluster = excluded.cluster,
        city_type = excluded.city_type,
        account_balance = excluded.account_balance,
        additional_trade_applicable = excluded.additional_trade_applicable,
        additional_trade_from = excluded.additional_trade_from,
        additional_trade_to = excluded.additional_trade_to,
        additional_trade_pct = excluded.additional_trade_pct,
        apd1_applicable = excluded.apd1_applicable,
        apd1_pct = excluded.apd1_pct,
        apd2_applicable = excluded.apd2_applicable,
        apd2_pct = excluded.apd2_pct,
        created_at = excluded.created_at,
        updated_at = excluded.updated_at,
        bill_to_street = excluded.bill_to_street,
        bill_to_block = excluded.bill_to_block,
        bill_to_city = excluded.bill_to_city,
        bill_to_zipcode = excluded.bill_to_zipcode,
        bill_to_state = excluded.bill_to_state,
        email = excluded.email,
        term_code = excluded.term_code,
        synced_at = excluded.synced_at;

      total := total + n;
      exit when n < page_size;
    end loop;

    if total = 0 then
      raise exception 'App Launcher customer_master is empty';
    end if;

    update sync_log
      set status = 'OK', finished_at = now(), rows_received = total,
          error = format('customers %s, skipped (no code/name) %s, payment_terms %s', total, skipped, terms)
      where id = log_id;
    return total;
  exception when others then
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$$;

-- security definer reads Vault: only the database owner (pg_cron) may run it.
revoke all on function public.sync_customer_master(integer) from public, anon, authenticated;

-- Every 30 minutes, offset from the sales/outstanding/receipts runs.
select cron.unschedule('sync-customer-master') where exists (select 1 from cron.job where jobname = 'sync-customer-master');
select cron.schedule('sync-customer-master', '17,47 * * * *', $$select public.sync_customer_master()$$);
