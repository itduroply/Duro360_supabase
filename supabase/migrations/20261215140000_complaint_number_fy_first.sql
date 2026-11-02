-- Complaint number format: <financial year>-<branch code>-<5-digit serial>, e.g. 2627-S2-00009
-- (was <branch code>-<financial year>-<serial>, e.g. S2-26-8).
--   financial year  April to March, both years' last two digits: 2025-26 -> 2526, 2026-27 -> 2627
--   branch code     selling_branches.code of the selling branch, as before
--   serial          5 digits with leading zeros; restarts at 1 for each branch in each financial year
-- Existing complaint numbers are not changed.
--
-- complaint_no_counter used the 2-digit year as its key ('26' for 2026-27). The key is now 4 digits
-- ('2627'). Each old counter is copied to its new key first, so the serial goes on from where it was
-- (S2-26-8 is followed by 2627-S2-00009, not by 00001).
--
-- file_complaint below is the live one from 20261210130000_complaint_drop_installation_context.sql;
-- only the complaint number lines changed.

insert into public.complaint_no_counter (branch_code, fy, last_serial)
select c.branch_code, c.fy || lpad(((c.fy::integer + 1) % 100)::text, 2, '0'), c.last_serial
from public.complaint_no_counter c
where c.fy ~ '^[0-9]{2}$'
on conflict on constraint complaint_no_counter_pkey
do update set last_serial = greatest(public.complaint_no_counter.last_serial, excluded.last_serial);

CREATE OR REPLACE FUNCTION public.file_complaint(complaint jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  if not exists (select 1 from public.dealer_sales where customer_code = code and selling_branch = sell_branch) then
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
  from public.dealer_sales s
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

  -- Complaint number: <financial year>-<branch code>-<5-digit serial>, e.g. 2627-S2-00009.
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
  no := fy_txt || '-' || b_code || '-' || lpad(ser_no::text, 5, '0');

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
$function$
;
