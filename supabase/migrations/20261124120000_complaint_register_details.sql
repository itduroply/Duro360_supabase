-- Register Complaint: more details saved with each complaint.
--
--   complaint_date        the day the complaint was filed (India date, set here)
--   dealer_mobile/email   copied from the dealer directory when the complaint is filed
--   physical_visit        Yes / No, and the visit date when Yes
--   manufacturing_factory where the invoice goods were made (source on the sales rows)
--
-- Two lookups change so the form can show these before saving:
--   complaint_dealers()  also returns the dealer's mobile_no and email
--   complaint_invoices() also returns manufacturing_factory
--
-- file_complaint() now also keeps the defective quantity and the primary and
-- secondary nature of each product line inside complaints.lines. Before this
-- they were sent by the form but not saved.
--
-- Needs 20261113120000_complaint_multi_branch.sql applied first.

alter table public.complaints
  add column if not exists complaint_date date not null default ((now() at time zone 'Asia/Kolkata')::date),
  add column if not exists dealer_mobile text,
  add column if not exists dealer_email text,
  add column if not exists physical_visit boolean not null default false,
  add column if not exists physical_visit_date date,
  add column if not exists manufacturing_factory text;

-- A visit date only makes sense when a visit happened.
alter table public.complaints drop constraint if exists complaints_visit_date_check;
alter table public.complaints
  add constraint complaints_visit_date_check
  check (physical_visit or physical_visit_date is null);

-- Existing complaints: the day they were created is the complaint date.
update public.complaints
set complaint_date = (created_at at time zone 'Asia/Kolkata')::date;

-- Dealers of one branch, now with mobile and email.
drop function if exists public.complaint_dealers(text);
create function public.complaint_dealers(p_branch text)
returns table (customer_code text, customer_name text, zone text, selling_branch text, mobile_no text, email text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;
  if p_branch not in (select a.branch_name from public.complaint_allowed_branches() a) then
    raise exception 'You can only file complaints for your own selling branches.';
  end if;

  return query
  select s.customer_code,
         coalesce(max(s.customer_name), max(d.customer_name), s.customer_code),
         max(s.zone),
         p_branch,
         nullif(trim(max(d.mobile_no)), ''),
         nullif(trim(max(d.email)), '')
  from public.dealer_sales s
  left join public.dealer_directory d on d.customer_code = s.customer_code
  where s.selling_branch = p_branch and s.customer_code is not null
  group by s.customer_code
  order by 2;
end;
$$;

-- Invoices of one dealer, now with the factory the goods came from.
drop function if exists public.complaint_invoices(text);
create function public.complaint_invoices(p_dealer_code text)
returns table (document_number text, document_date date, net_amount numeric, manufacturing_factory text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  return query
  select s.document_number,
         max(s.document_date),
         sum(s.net_amount),
         string_agg(distinct nullif(trim(s.source_name), ''), ', ')
  from public.dealer_sales s
  where s.customer_code = p_dealer_code
    and s.document_number is not null
  group by s.document_number
  having sum(s.net_amount) > 0
  order by max(s.document_date) desc nulls last, s.document_number desc
  limit 300;
end;
$$;

revoke all on function public.complaint_dealers(text) from public;
revoke all on function public.complaint_invoices(text) from public;
grant execute on function public.complaint_dealers(text) to authenticated;
grant execute on function public.complaint_invoices(text) to authenticated;

-- Registers a complaint. Same checks as before, plus the new details.
create or replace function public.file_complaint(complaint jsonb)
returns text
language plpgsql
security definer
set search_path = public
as $$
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
  if cardinality(photos) = 0 then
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

  no := 'CMP-' || to_char(now() at time zone 'Asia/Kolkata', 'YYYY') || '-'
        || lpad(nextval('public.complaint_no_seq')::text, 6, '0');

  insert into public.complaints (
    id, complaint_no, origin, dealer_code, dealer_name, branch_name, selling_branch,
    customer_name, customer_mobile, invoice_no, invoice_date, lines, amount,
    installation_context, remarks, invoice_path, photo_paths, extra_paths, filed_by_name,
    complaint_date, dealer_mobile, dealer_email, physical_visit, physical_visit_date, manufacturing_factory
  )
  values (
    new_id, no, org, dealer_row.customer_code, coalesce(dealer_row.customer_name, dealer_row.customer_code), branch, sell_branch,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_name') end,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_mobile') end,
    inv_no, inv_date, chosen,
    (complaint ->> 'amount')::numeric,
    nullif(trim(coalesce(complaint ->> 'installation_context', '')), ''),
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
$$;

revoke all on function public.file_complaint(jsonb) from public;
grant execute on function public.file_complaint(jsonb) to authenticated;
