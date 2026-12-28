-- Complaint: invoices and product lines for 2023-24, 2024-25 and 2025-26.
--
-- Problem: the invoice dropdown (20261225120000) lists closed-year invoices from
-- dealer_sales_history, but that table held only document totals. Product lines
-- were read from dealer_sales (open year only), so a closed-year invoice showed
-- no product lines.
--
-- Launcher "DUROPLY".sales_data is line level (one row per item line). This
-- migration:
--   1. adds the line columns to dealer_sales_history,
--   2. makes sync_sales_history copy them, with an optional start id for a re-pull,
--   3. adds complaint_sales_lines: open-year lines, plus closed-year lines for
--      documents not in dealer_sales,
--   4. points complaint_invoice_lines, complaint_addable_lines, complaint_invoices
--      and file_complaint at it.
--
-- After running this file, re-pull the history once (see the end of this file).

-- 1. Line columns ------------------------------------------------------------
alter table public.dealer_sales_history
  add column if not exists item_code text,
  add column if not exists item_name text,
  add column if not exists brand text,
  add column if not exists thickness numeric(10,2),
  add column if not exists length_name numeric(10,4),
  add column if not exists width_name numeric(10,4),
  add column if not exists quantity_pcs numeric(18,3),
  add column if not exists uom_code text,
  add column if not exists source_name text,
  add column if not exists billing_branch_name text,
  add column if not exists selling_branch text,
  add column if not exists customer_name text;

create index if not exists dealer_sales_history_customer_document_idx
  on public.dealer_sales_history (customer_code, document_number);

-- 2. Sync with line columns -------------------------------------------------
-- p_from_id: start after this Launcher id instead of after our highest src_id.
-- Used once to re-pull rows that were copied before the line columns existed.
drop function if exists public.sync_sales_history(integer);

create function public.sync_sales_history(max_pages integer default 20, p_from_id bigint default null)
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

    if p_from_id is not null then
      last_id := p_from_id;
    else
      select coalesce(max(src_id), 0) into last_id from dealer_sales_history;
    end if;

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    for page in 1..max_pages loop
      -- GET only: this function must never write to App Launcher.
      select * into resp from http((
        'GET',
        base_url || '/rest/v1/sales_data'
          || '?select=id,financial_year,document_type,document_number,document_date,customer_code,basic_amount,tax_amount,net_amount'
          -- sales_data has both itemcode and item_code (and so on). Read both; the filled one wins.
          || ',itemcode,itemname,uomcode,item_code,item_name,uom_code,brand,thickness,length_name,width_name,quantity_pcs'
          || ',source_name,billing_branch_name,selling_branch,customer_name'
          || '&financial_year=gte.2023-2024'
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
        basic_amount, tax_amount, net_amount,
        item_code, item_name, brand, thickness, length_name, width_name, quantity_pcs, uom_code,
        source_name, billing_branch_name, selling_branch, customer_name, synced_at
      )
      select r.id, r.financial_year, r.document_type, r.document_number, r.document_date, r.customer_code,
        r.basic_amount, r.tax_amount, r.net_amount,
        coalesce(nullif(trim(r.itemcode), ''), nullif(trim(r.item_code), '')),
        coalesce(nullif(trim(r.itemname), ''), nullif(trim(r.item_name), '')),
        r.brand, r.thickness,
        -- length_name and width_name are text in sales_data: keep plain numbers only.
        case when trim(r.length_name) ~ '^[0-9]+(\.[0-9]+)?$' then trim(r.length_name)::numeric end,
        case when trim(r.width_name) ~ '^[0-9]+(\.[0-9]+)?$' then trim(r.width_name)::numeric end,
        r.quantity_pcs, coalesce(nullif(trim(r.uomcode), ''), nullif(trim(r.uom_code), '')),
        r.source_name, r.billing_branch_name, r.selling_branch, r.customer_name, now()
      from jsonb_to_recordset(batch) as r (
        id bigint, financial_year text, document_type text, document_number text, document_date date,
        customer_code text, basic_amount numeric, tax_amount numeric, net_amount numeric,
        itemcode text, itemname text, uomcode text, item_code text, item_name text, uom_code text,
        brand text, thickness numeric, length_name text, width_name text,
        quantity_pcs numeric, source_name text, billing_branch_name text,
        selling_branch text, customer_name text
      )
      on conflict (src_id) do update set
        financial_year = excluded.financial_year, document_type = excluded.document_type,
        document_number = excluded.document_number, document_date = excluded.document_date,
        customer_code = excluded.customer_code, basic_amount = excluded.basic_amount,
        tax_amount = excluded.tax_amount, net_amount = excluded.net_amount,
        item_code = excluded.item_code, item_name = excluded.item_name, brand = excluded.brand,
        thickness = excluded.thickness, length_name = excluded.length_name, width_name = excluded.width_name,
        quantity_pcs = excluded.quantity_pcs, uom_code = excluded.uom_code,
        source_name = excluded.source_name, billing_branch_name = excluded.billing_branch_name,
        selling_branch = excluded.selling_branch, customer_name = excluded.customer_name,
        synced_at = now();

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

revoke all on function public.sync_sales_history(integer, bigint) from public, anon, authenticated;

-- 3. One source of invoice lines for complaints ----------------------------
-- Open-year lines from dealer_sales. Closed-year lines from dealer_sales_history,
-- only for a document that dealer_sales does not hold.
create or replace view public.complaint_sales_lines as
select s.customer_code, s.document_number, s.document_date, s.item_code, s.item_name, s.brand,
       s.thickness, s.length_name, s.width_name, s.quantity_pcs, s.uom_code,
       s.source_name, s.billing_branch_name, s.selling_branch
from public.dealer_sales s
union all
select h.customer_code, h.document_number, h.document_date, h.item_code, h.item_name, h.brand,
       h.thickness, h.length_name, h.width_name, h.quantity_pcs, h.uom_code,
       h.source_name, h.billing_branch_name, h.selling_branch
from public.dealer_sales_history h
where h.document_date >= date '2023-04-01'
  and not exists (
    select 1 from public.dealer_sales s
    where s.customer_code = h.customer_code and s.document_number = h.document_number
  );

-- Read only inside the security definer functions below, never from the browser.
revoke all on public.complaint_sales_lines from public, anon, authenticated;

-- 4a. Product lines of one invoice ------------------------------------------
create or replace function public.complaint_invoice_lines(p_dealer_code text, p_document_number text)
returns table(line_key text, document_date date, item_code text, item_name text, brand text, thickness numeric, length_m numeric, width_m numeric, quantity numeric, uom_code text)
language plpgsql
stable security definer
set search_path to 'public'
as $function$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  return query
  select concat_ws('|', coalesce(s.item_code, ''), coalesce(s.thickness::text, ''),
                        coalesce(s.length_name::text, ''), coalesce(s.width_name::text, '')),
         max(s.document_date), coalesce(s.item_code, ''), max(s.item_name), max(s.brand),
         s.thickness, s.length_name, s.width_name, sum(s.quantity_pcs), max(s.uom_code)
  from public.complaint_sales_lines s
  where s.customer_code = p_dealer_code and s.document_number = p_document_number
  group by coalesce(s.item_code, ''), s.thickness, s.length_name, s.width_name
  having coalesce(sum(s.quantity_pcs), 0) > 0
  order by max(s.item_name), s.thickness, s.length_name;
end;
$function$;

-- 4b. Products that can still be added while editing -------------------------
create or replace function public.complaint_addable_lines(p_complaint uuid)
returns table(line_key text, item_code text, item_name text, brand text, thickness numeric, length_m numeric, width_m numeric, quantity numeric, uom_code text, qty_left numeric)
language plpgsql
stable security definer
set search_path to 'public'
as $function$
declare
  c public.complaints%rowtype;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found
     or not coalesce((public.complaint_edit_rights(p_complaint) ->> 'canEditComplaint')::boolean, false) then
    raise exception 'You cannot edit this complaint.';
  end if;

  return query
  with inv as (
    select concat_ws('|', coalesce(s.item_code, ''), coalesce(s.thickness::text, ''),
                          coalesce(s.length_name::text, ''), coalesce(s.width_name::text, '')) as k,
           coalesce(s.item_code, '') as code,
           max(s.item_name) as nm,
           max(s.brand) as br,
           s.thickness as th,
           s.length_name as ln,
           s.width_name as wd,
           sum(s.quantity_pcs) as qty,
           max(s.uom_code) as uom
    from public.complaint_sales_lines s
    where s.customer_code = c.dealer_code and s.document_number = c.invoice_no
    group by coalesce(s.item_code, ''), s.thickness, s.length_name, s.width_name
    having coalesce(sum(s.quantity_pcs), 0) > 0
  ),
  used as (
    select i.k,
           i.qty - coalesce((
             select sum(coalesce((e ->> 'qty_defective')::numeric, 0))
             from jsonb_array_elements(c.lines) e
             where coalesce(e ->> 'item_code', '') = i.code
               and (e ->> 'thickness')::numeric is not distinct from i.th
               and (e ->> 'length_m')::numeric is not distinct from i.ln
               and (e ->> 'width_m')::numeric is not distinct from i.wd
           ), 0) as left_qty
    from inv i
  )
  select i.k, i.code, i.nm, i.br, i.th, i.ln, i.wd, i.qty, i.uom, u.left_qty
  from inv i
  join used u on u.k = i.k
  where u.left_qty > 0
  order by i.nm, i.th, i.ln;
end;
$function$;

-- 4c. Invoice dropdown: factory and billing branch now known for closed years too.
create or replace function public.complaint_invoices(p_dealer_code text)
returns table(document_number text, document_date date, net_amount numeric, manufacturing_factory text, billing_branch text)
language plpgsql
stable security definer
set search_path to 'public'
as $function$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  return query
  with cur as (
    select s.document_number,
           max(s.document_date) as document_date,
           sum(s.net_amount) as net_amount,
           string_agg(distinct nullif(trim(s.source_name), ''), ', ') as manufacturing_factory,
           string_agg(distinct nullif(trim(s.billing_branch_name), ''), ', ') as billing_branch
    from public.dealer_sales s
    where s.customer_code = p_dealer_code
      and s.document_number is not null
    group by s.document_number
  ),
  hist as (
    select h.document_number,
           max(h.document_date) as document_date,
           sum(h.net_amount) as net_amount,
           string_agg(distinct nullif(trim(h.source_name), ''), ', ') as manufacturing_factory,
           string_agg(distinct nullif(trim(h.billing_branch_name), ''), ', ') as billing_branch
    from public.dealer_sales_history h
    where h.customer_code = p_dealer_code
      and h.document_number is not null
      and h.document_date >= date '2023-04-01'
      and not exists (select 1 from cur c where c.document_number = h.document_number)
    group by h.document_number
  )
  select a.document_number, a.document_date, a.net_amount, a.manufacturing_factory, a.billing_branch
  from (select * from cur union all select * from hist) a
  where a.net_amount > 0
  order by a.document_date desc nulls last, a.document_number desc
  limit 1000;
end;
$function$;

-- 4d. file_complaint: selling-branch check and factory read closed-year lines too.
create or replace function public.file_complaint(complaint jsonb)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  new_id uuid := (complaint ->> 'id')::uuid;
  org text := complaint ->> 'origin';
  code text := complaint ->> 'dealer_code';
  inv_no text := trim(coalesce(complaint ->> 'invoice_no', ''));
  sell_branch text := trim(coalesce(complaint ->> 'selling_branch', ''));
  folder text := (complaint ->> 'id') || '/';
  visit boolean := coalesce((complaint ->> 'physical_visit')::boolean, false);
  visit_date date := nullif(complaint ->> 'physical_visit_date', '')::date;
  today date := (now() at time zone 'Asia/Kolkata')::date;
  photos text[];
  extras text[];
  keys text[];
  dealer_row record;
  branch text;
  filer text;
  chosen jsonb;
  inv_date date;
  factory text;
  d_mobile text;
  d_email text;
  no text;
  b_code text;
  fy_start integer;
  fy_txt text;
  ser_no integer;
  p text;
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to file complaints.';
  end if;
  if org not in ('DEALER', 'END_CUSTOMER') then
    raise exception 'Choose Dealer or End-Customer.';
  end if;

  if not exists (select 1 from public.selling_branches where name = sell_branch) then
    raise exception 'Select a selling branch.';
  end if;
  if sell_branch not in (select a.branch_name from public.complaint_allowed_branches() a) then
    raise exception 'You can only file complaints for your own selling branches.';
  end if;

  select customer_code, customer_name into dealer_row
  from public.dealer_directory where customer_code = code;
  if dealer_row.customer_code is null then
    select s.customer_code, coalesce(max(s.customer_name), s.customer_code) as customer_name into dealer_row
    from public.dealer_sales s where s.customer_code = code
    group by s.customer_code;
  end if;
  if dealer_row.customer_code is null then
    raise exception 'Select a dealer.';
  end if;
  if not exists (select 1 from public.complaint_sales_lines where customer_code = code and selling_branch = sell_branch) then
    raise exception 'This dealer has no sales in the selected selling branch.';
  end if;

  select nullif(trim(mobile_no), ''), nullif(trim(email), '') into d_mobile, d_email
  from public.dealer_directory where customer_code = code;

  if org = 'END_CUSTOMER'
     and (length(trim(coalesce(complaint ->> 'customer_name', ''))) = 0
          or coalesce(complaint ->> 'customer_mobile', '') !~ '^[6-9][0-9]{9}$') then
    raise exception 'Enter the customer name and a 10-digit mobile number.';
  end if;

  if visit then
    if visit_date is null then
      raise exception 'Enter the physical visit date.';
    end if;
    if visit_date > today then
      raise exception 'The physical visit date cannot be in the future.';
    end if;
  else
    visit_date := null;
  end if;

  select array(select jsonb_array_elements_text(coalesce(complaint -> 'line_keys', '[]'::jsonb))) into keys;
  select jsonb_agg(
           jsonb_build_object(
             'item_name', l.item_name, 'brand', l.brand, 'quantity', l.quantity, 'uom', l.uom_code,
             'item_code', l.item_code, 'thickness', l.thickness, 'length_m', l.length_m, 'width_m', l.width_m,
             'qty_defective', df.qty_defective,
             'primary_nature', nullif(trim(coalesce(df.primary_nature, '')), ''),
             'secondary_nature', nullif(trim(coalesce(df.secondary_nature, '')), '')
           ) order by l.item_name),
         max(l.document_date)
    into chosen, inv_date
  from public.complaint_invoice_lines(code, inv_no) l
  left join jsonb_to_recordset(coalesce(complaint -> 'line_defects', '[]'::jsonb))
       as df(line_key text, qty_defective numeric, primary_nature text, secondary_nature text)
       on df.line_key = l.line_key
  where l.line_key = any (keys);
  if chosen is null then
    raise exception 'Select at least one product line from the invoice.';
  end if;

  select string_agg(distinct nullif(trim(s.source_name), ''), ', ') into factory
  from public.complaint_sales_lines s
  where s.customer_code = code and s.document_number = inv_no;

  if coalesce((complaint ->> 'amount')::numeric, 0) <= 0 then
    raise exception 'Enter the complaint amount.';
  end if;

  select array(select jsonb_array_elements_text(coalesce(complaint -> 'photo_paths', '[]'::jsonb))) into photos;
  select array(select jsonb_array_elements_text(coalesce(complaint -> 'extra_paths', '[]'::jsonb))) into extras;
  if cardinality(photos) < 1 then
    raise exception 'Attach at least one site photograph.';
  end if;

  -- Every file must sit in this complaint's folder and really be uploaded.
  foreach p in array (array[complaint ->> 'invoice_path'] || photos || extras) loop
    if p is null
       or left(p, length(folder)) <> folder
       or not exists (select 1 from storage.objects where bucket_id = 'complaint-docs' and name = p) then
      raise exception 'Upload the files again.';
    end if;
  end loop;

  select b.name into branch
  from public.profiles pr
  left join public.selling_branches b on b.id = pr.selling_branch_id
  where pr.id = auth.uid();
  select name into filer from public.profiles where id = auth.uid();

  -- Complaint number: <financial year>-<branch code>-<6-digit serial>, e.g. 2627-S2-000009.
  -- Financial year April to March, written as both years' last two digits (2026-27 -> 2627).
  -- The serial restarts at 1 for each branch in each financial year.
  select coalesce(nullif(trim(sb.code), ''), 'NA') into b_code from public.selling_branches sb where sb.name = sell_branch;
  fy_start := case when extract(month from now() at time zone 'Asia/Kolkata') >= 4
                   then extract(year from now() at time zone 'Asia/Kolkata')::integer
                   else extract(year from now() at time zone 'Asia/Kolkata')::integer - 1 end;
  fy_txt := lpad((fy_start % 100)::text, 2, '0') || lpad(((fy_start + 1) % 100)::text, 2, '0');
  insert into public.complaint_no_counter as n (branch_code, fy, last_serial)
  values (b_code, fy_txt, 1)
  on conflict on constraint complaint_no_counter_pkey do update set last_serial = n.last_serial + 1
  returning n.last_serial into ser_no;
  no := fy_txt || '-' || b_code || '-' || lpad(ser_no::text, 6, '0');

  insert into public.complaints (
    id, complaint_no, origin, dealer_code, dealer_name, branch_name, selling_branch,
    customer_name, customer_mobile, lead_number, invoice_no, invoice_date, lines, amount,
    remarks, invoice_path, photo_paths, extra_paths, filed_by_name,
    complaint_date, dealer_mobile, dealer_email, physical_visit, physical_visit_date, manufacturing_factory
  )
  values (
    new_id, no, org, dealer_row.customer_code, coalesce(dealer_row.customer_name, dealer_row.customer_code), branch, sell_branch,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_name') end,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_mobile') end,
    case when org = 'END_CUSTOMER' then nullif(trim(coalesce(complaint ->> 'lead_number', '')), '') end,
    inv_no, inv_date, chosen,
    (complaint ->> 'amount')::numeric,
    nullif(trim(coalesce(complaint ->> 'remarks', '')), ''),
    complaint ->> 'invoice_path', photos, extras, filer,
    today, d_mobile, d_email, visit, visit_date, factory
  );

  insert into public.complaint_lines (
    complaint_id, invoice_no, invoice_date, item_code, item_name, brand,
    thickness, length_m, width_m, qty_supplied, uom_code
  )
  select new_id, inv_no, l.document_date, l.item_code, l.item_name, l.brand,
         l.thickness, l.length_m, l.width_m, l.quantity, l.uom_code
  from public.complaint_invoice_lines(code, inv_no) l
  where l.line_key = any (keys);

  return no;
end;
$function$;

-- 5. Re-pull the history once, with line columns (run by hand, one at a time) --
-- About 155,000 rows for 2024-25 and 2025-26, plus 2023-24. Each call reads up to 80,000 rows.
--   select public.sync_sales_history(80, 0);
--   select public.sync_sales_history(80, (select max(src_id) from public.dealer_sales_history where synced_at > now() - interval '1 hour'));
--   (repeat the second line until it returns 0)
--   select status, rows_received, error from public.sync_log where job = 'sales_history' order by id desc limit 3;
-- Check: closed-year rows now carry items.
--   select count(*) filter (where item_code is not null) as with_item, count(*) from public.dealer_sales_history;
