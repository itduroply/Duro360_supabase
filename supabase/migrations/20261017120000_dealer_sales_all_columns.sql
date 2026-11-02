-- dealer_sales now holds every column of App Launcher's "DUROPLY".sales, not
-- just the nine the invoice page needs. The Invoices page and the
-- dealer_documents view are unchanged: they still read the same columns.
--
-- Name changes from the source, so nothing clashes with this table's own
-- columns:
--   sales.id          -> src_id          (primary key, as before)
--   sales.synced_at   -> src_synced_at   (sync watermark, as before)
--   sales.created_at  -> src_created_at
-- dealer_sales.synced_at stays "when this portal last wrote the row".
--
-- App Launcher is READ-ONLY for this portal: sync_sales() only sends GET.
--
-- After applying, rows already here have empty new columns. The statement at
-- the end clears the watermark so the next runs of sync_sales() re-fetch every
-- row (about 1000 rows x 20 pages per run; it finishes over a few runs).
-- Check progress with:
--   select * from public.sync_log order by id desc limit 5;
--   select count(*) filter (where sub_brand_name is not null) as filled, count(*) from public.dealer_sales;

alter table public.dealer_sales
  add column if not exists row_no bigint,
  add column if not exists sales_order_no text,
  add column if not exists sales_order_date date,
  add column if not exists customer_name text,
  add column if not exists customer_group text,
  add column if not exists agent_salesman_name text,
  add column if not exists city text,
  add column if not exists state text,
  add column if not exists zone text,
  add column if not exists market_name text,
  add column if not exists cluster_name text,
  add column if not exists type_of_city text,
  add column if not exists billing_branch_name text,
  add column if not exists selling_branch_code text,
  add column if not exists selling_branch text,
  add column if not exists secondary_selling_branch text,
  add column if not exists brand text,
  add column if not exists product_segment_description text,
  add column if not exists sub_brand_name text,
  add column if not exists item_code text,
  add column if not exists item_name text,
  add column if not exists quantity_pcs numeric(18,3),
  add column if not exists uom_code text,
  add column if not exists quantity_na numeric(18,3),
  add column if not exists quantity_sqmt numeric(18,3),
  add column if not exists thickness numeric(10,2),
  add column if not exists length_name numeric(10,4),
  add column if not exists width_name numeric(10,4),
  add column if not exists hsn_sac text,
  add column if not exists batch_number text,
  add column if not exists month text,
  add column if not exists year integer,
  add column if not exists ntd_specie_code text,
  add column if not exists ntd_specie_name text,
  add column if not exists grade_name text,
  add column if not exists source_code text,
  add column if not exists source_name text,
  add column if not exists group_status text,
  add column if not exists group_grade text,
  add column if not exists group_size text,
  add column if not exists total_weight numeric(18,3),
  add column if not exists src_created_at timestamptz,
  add column if not exists invoice_rate numeric,
  add column if not exists trade_discount numeric,
  add column if not exists additional_trade_discount numeric,
  add column if not exists special_discount numeric,
  add column if not exists apd1_amount numeric,
  add column if not exists apd2_amount numeric,
  add column if not exists cgst_rate numeric,
  add column if not exists cgst_amount numeric,
  add column if not exists sgst_rate numeric,
  add column if not exists sgst_amount numeric,
  add column if not exists igst_rate numeric,
  add column if not exists igst_amount numeric,
  add column if not exists grade_id text,
  add column if not exists grade_code text,
  add column if not exists category_name text,
  add column if not exists debit_credit_note_type text,
  add column if not exists remarks text;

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
      -- select=* : every column of App Launcher's sales table.
      url := base_url || '/rest/v1/sales'
        || '?select=*'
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

-- create or replace keeps the earlier revoke; stated again so it is explicit.
revoke all on function public.sync_sales(integer) from public, anon, authenticated;

-- Force a full re-fetch so the new columns fill for rows that already exist.
update public.dealer_sales set src_synced_at = null where src_synced_at is not null;
