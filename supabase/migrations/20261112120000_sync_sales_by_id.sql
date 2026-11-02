-- Since 10 Nov 2026 sync_sales() received 0 rows on every run, and the
-- 21:00 UTC reconcile_sales() then deleted the whole dealer_sales table
-- (49,821 rows), so every current-year sales figure in the portal read 0.
--
-- Cause: sync_sales() only asked Launcher for rows by synced_at
-- (synced_at=not.is.null, then synced_at > watermark). Launcher's daily
-- reload gives every sales line a new id, and those rows arrive with no
-- synced_at, so the watermark query never saw them.
--
-- Fix: two passes.
--   1. New rows by id: everything with id above our highest src_id, ordered
--      by id. This does not depend on synced_at at all and uses Launcher's
--      primary key, so it is also the query least likely to time out.
--   2. Rows changed in place: the old synced_at watermark, unchanged. It runs
--      in its own sub-block so a Launcher timeout there cannot roll back the
--      rows pass 1 already saved.
--
-- App Launcher stays READ-ONLY for this portal: GET only.
-- Known limit: pass 1 assumes Launcher never restarts ids below our highest
-- src_id. reconcile_sales() keeps such rows (it only deletes ids <= Launcher's
-- max id), so if that ever happens, truncate dealer_sales and let the next
-- run reload it.

-- One batch of Launcher rows into dealer_sales. Every column of Launcher's
-- sales table (same list as 20261017_dealer_sales_all_columns), shared by both
-- passes.
create or replace function public.upsert_dealer_sales_batch(batch jsonb)
returns integer
language plpgsql
set search_path = public
as $$
declare
  n integer;
begin
  insert into dealer_sales as d (
    src_id,
    document_type,
    document_number,
    document_date,
    posting_date,
    customer_code,
    basic_amount,
    tax_amount,
    net_amount,
    row_no,
    sales_order_no,
    sales_order_date,
    customer_name,
    customer_group,
    agent_salesman_name,
    city,
    state,
    zone,
    market_name,
    cluster_name,
    type_of_city,
    billing_branch_name,
    selling_branch_code,
    selling_branch,
    secondary_selling_branch,
    brand,
    product_segment_description,
    sub_brand_name,
    item_code,
    item_name,
    quantity_pcs,
    uom_code,
    quantity_na,
    quantity_sqmt,
    thickness,
    length_name,
    width_name,
    hsn_sac,
    batch_number,
    month,
    year,
    ntd_specie_code,
    ntd_specie_name,
    grade_name,
    source_code,
    source_name,
    group_status,
    group_grade,
    group_size,
    total_weight,
    src_created_at,
    invoice_rate,
    trade_discount,
    additional_trade_discount,
    special_discount,
    apd1_amount,
    apd2_amount,
    cgst_rate,
    cgst_amount,
    sgst_rate,
    sgst_amount,
    igst_rate,
    igst_amount,
    grade_id,
    grade_code,
    category_name,
    debit_credit_note_type,
    remarks,
    src_synced_at,
    synced_at
  )
  select
    r.id,
    r.document_type,
    r.document_number,
    r.document_date,
    r.posting_date,
    r.customer_code,
    r.basic_amount,
    r.tax_amount,
    r.net_amount,
    r.row_no,
    r.sales_order_no,
    r.sales_order_date,
    r.customer_name,
    r.customer_group,
    r.agent_salesman_name,
    r.city,
    r.state,
    r.zone,
    r.market_name,
    r.cluster_name,
    r.type_of_city,
    r.billing_branch_name,
    r.selling_branch_code,
    r.selling_branch,
    r.secondary_selling_branch,
    r.brand,
    r.product_segment_description,
    r.sub_brand_name,
    r.item_code,
    r.item_name,
    r.quantity_pcs,
    r.uom_code,
    r.quantity_na,
    r.quantity_sqmt,
    r.thickness,
    r.length_name,
    r.width_name,
    r.hsn_sac,
    r.batch_number,
    r.month,
    r.year,
    r.ntd_specie_code,
    r.ntd_specie_name,
    r.grade_name,
    r.source_code,
    r.source_name,
    r.group_status,
    r.group_grade,
    r.group_size,
    r.total_weight,
    r.created_at,
    r.invoice_rate,
    r.trade_discount,
    r.additional_trade_discount,
    r.special_discount,
    r.apd1_amount,
    r.apd2_amount,
    r.cgst_rate,
    r.cgst_amount,
    r.sgst_rate,
    r.sgst_amount,
    r.igst_rate,
    r.igst_amount,
    r.grade_id,
    r.grade_code,
    r.category_name,
    r.debit_credit_note_type,
    r.remarks,
    r.synced_at,
    now()
  from jsonb_to_recordset(batch) as r (
    id bigint,
    document_type text,
    document_number text,
    document_date date,
    posting_date date,
    customer_code text,
    basic_amount numeric,
    tax_amount numeric,
    net_amount numeric,
    row_no bigint,
    sales_order_no text,
    sales_order_date date,
    customer_name text,
    customer_group text,
    agent_salesman_name text,
    city text,
    state text,
    zone text,
    market_name text,
    cluster_name text,
    type_of_city text,
    billing_branch_name text,
    selling_branch_code text,
    selling_branch text,
    secondary_selling_branch text,
    brand text,
    product_segment_description text,
    sub_brand_name text,
    item_code text,
    item_name text,
    quantity_pcs numeric(18,3),
    uom_code text,
    quantity_na numeric(18,3),
    quantity_sqmt numeric(18,3),
    thickness numeric(10,2),
    length_name numeric(10,4),
    width_name numeric(10,4),
    hsn_sac text,
    batch_number text,
    month text,
    year integer,
    ntd_specie_code text,
    ntd_specie_name text,
    grade_name text,
    source_code text,
    source_name text,
    group_status text,
    group_grade text,
    group_size text,
    total_weight numeric(18,3),
    created_at timestamptz,
    invoice_rate numeric,
    trade_discount numeric,
    additional_trade_discount numeric,
    special_discount numeric,
    apd1_amount numeric,
    apd2_amount numeric,
    cgst_rate numeric,
    cgst_amount numeric,
    sgst_rate numeric,
    sgst_amount numeric,
    igst_rate numeric,
    igst_amount numeric,
    grade_id text,
    grade_code text,
    category_name text,
    debit_credit_note_type text,
    remarks text,
    synced_at timestamptz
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
    row_no = excluded.row_no,
    sales_order_no = excluded.sales_order_no,
    sales_order_date = excluded.sales_order_date,
    customer_name = excluded.customer_name,
    customer_group = excluded.customer_group,
    agent_salesman_name = excluded.agent_salesman_name,
    city = excluded.city,
    state = excluded.state,
    zone = excluded.zone,
    market_name = excluded.market_name,
    cluster_name = excluded.cluster_name,
    type_of_city = excluded.type_of_city,
    billing_branch_name = excluded.billing_branch_name,
    selling_branch_code = excluded.selling_branch_code,
    selling_branch = excluded.selling_branch,
    secondary_selling_branch = excluded.secondary_selling_branch,
    brand = excluded.brand,
    product_segment_description = excluded.product_segment_description,
    sub_brand_name = excluded.sub_brand_name,
    item_code = excluded.item_code,
    item_name = excluded.item_name,
    quantity_pcs = excluded.quantity_pcs,
    uom_code = excluded.uom_code,
    quantity_na = excluded.quantity_na,
    quantity_sqmt = excluded.quantity_sqmt,
    thickness = excluded.thickness,
    length_name = excluded.length_name,
    width_name = excluded.width_name,
    hsn_sac = excluded.hsn_sac,
    batch_number = excluded.batch_number,
    month = excluded.month,
    year = excluded.year,
    ntd_specie_code = excluded.ntd_specie_code,
    ntd_specie_name = excluded.ntd_specie_name,
    grade_name = excluded.grade_name,
    source_code = excluded.source_code,
    source_name = excluded.source_name,
    group_status = excluded.group_status,
    group_grade = excluded.group_grade,
    group_size = excluded.group_size,
    total_weight = excluded.total_weight,
    src_created_at = excluded.src_created_at,
    invoice_rate = excluded.invoice_rate,
    trade_discount = excluded.trade_discount,
    additional_trade_discount = excluded.additional_trade_discount,
    special_discount = excluded.special_discount,
    apd1_amount = excluded.apd1_amount,
    apd2_amount = excluded.apd2_amount,
    cgst_rate = excluded.cgst_rate,
    cgst_amount = excluded.cgst_amount,
    sgst_rate = excluded.sgst_rate,
    sgst_amount = excluded.sgst_amount,
    igst_rate = excluded.igst_rate,
    igst_amount = excluded.igst_amount,
    grade_id = excluded.grade_id,
    grade_code = excluded.grade_code,
    category_name = excluded.category_name,
    debit_credit_note_type = excluded.debit_credit_note_type,
    remarks = excluded.remarks,
    src_synced_at = excluded.src_synced_at,
    synced_at = now();
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function public.upsert_dealer_sales_batch(jsonb) from public, anon, authenticated;

create or replace function public.sync_sales(max_pages integer default 20)
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  page_size constant integer := 1000;
  base_url text;
  api_key text;
  headers extensions.http_header[];
  log_id bigint;
  max_src_id bigint;
  last_synced timestamptz;
  last_id bigint;
  since_text text;
  url text;
  resp extensions.http_response;
  batch jsonb;
  n integer;
  total integer := 0;
  pages_used integer := 0;
  pass2_error text;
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

    headers := array[
      http_header('apikey', api_key),
      http_header('Authorization', 'Bearer ' || api_key),
      http_header('Accept-Profile', 'DUROPLY')
    ];
    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    -- Pass 1: new rows, by id.
    select coalesce(max(src_id), 0) into max_src_id from dealer_sales;
    while pages_used < max_pages loop
      pages_used := pages_used + 1;
      url := base_url || '/rest/v1/sales?select=*'
        || '&id=gt.' || max_src_id || '&order=id.asc&limit=' || page_size;

      -- GET only: this function must never write to App Launcher.
      select * into resp from http(('GET', url, headers, null, null)::http_request);
      if resp.status <> 200 then
        raise exception 'App Launcher HTTP %: %', resp.status, left(resp.content, 500);
      end if;

      batch := resp.content::jsonb;
      n := jsonb_array_length(batch);
      exit when n = 0;

      perform upsert_dealer_sales_batch(batch);
      total := total + n;
      max_src_id := (batch -> (n - 1) ->> 'id')::bigint;
      exit when n < page_size;
    end loop;

    -- Pass 2: rows changed in place since the last run (synced_at watermark).
    -- Its own sub-block: an error here is logged, but pass 1 is kept.
    begin
      select src_synced_at, src_id into last_synced, last_id
      from dealer_sales
      where src_synced_at is not null
      order by src_synced_at desc, src_id desc
      limit 1;

      while pages_used < max_pages loop
        pages_used := pages_used + 1;
        url := base_url || '/rest/v1/sales?select=*'
          || '&order=synced_at.asc,id.asc&limit=' || page_size;
        if last_synced is null then
          url := url || '&synced_at=not.is.null';
        else
          since_text := to_char(last_synced at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
          url := url || '&or=(synced_at.gt.' || since_text
            || ',and(synced_at.eq.' || since_text || ',id.gt.' || last_id || '))';
        end if;

        select * into resp from http(('GET', url, headers, null, null)::http_request);
        if resp.status <> 200 then
          raise exception 'App Launcher HTTP %: %', resp.status, left(resp.content, 500);
        end if;

        batch := resp.content::jsonb;
        n := jsonb_array_length(batch);
        exit when n = 0;

        perform upsert_dealer_sales_batch(batch);
        total := total + n;
        last_synced := (batch -> (n - 1) ->> 'synced_at')::timestamptz;
        last_id := (batch -> (n - 1) ->> 'id')::bigint;
        exit when n < page_size;
      end loop;
    exception when others then
      pass2_error := 'changed-rows pass: ' || sqlerrm;
    end;

    update sync_log
      set status = 'OK', finished_at = now(), rows_received = total, error = pass2_error
      where id = log_id;
    return total;
  exception when others then
    -- The upserts above roll back; the log row (inserted before this block) stays.
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$$;
revoke all on function public.sync_sales(integer) from public, anon, authenticated;

-- One-time reload: rows copied before this version carried only the first ten
-- columns. Empty the table so the next run pulls every row again by id, with
-- all columns. Run by hand afterwards: select public.sync_sales(60);
delete from public.dealer_sales;
