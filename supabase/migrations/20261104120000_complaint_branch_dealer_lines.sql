-- File Complaint: Selling Branch -> Dealer -> Invoice -> product lines.
--
--   Selling Branch  : picked first, from selling_branches.
--   Dealer          : the dealers who have sales (dealer_sales) in that branch.
--   Invoice Number  : the dealer's invoices (unchanged, complaint_invoices).
--   Product lines   : one row per invoice number + invoice date + item +
--                     thickness + size, with the quantity supplied.
--
-- Every product line chosen on a complaint is saved as its own row in
-- complaint_lines, so each can be listed, counted and checked on its own.
-- The unique key is invoice number + invoice date + thickness + size. Item
-- code is part of the key too: one invoice can carry a BWP and an MR sheet
-- of the same thickness and size, and those are two different lines.
--
-- Needs 20261028120000_add_complaints.sql applied first.

alter table public.complaints
  add column if not exists selling_branch text;

-- A dealer can be in dealer_sales without being in dealer_directory (a few
-- are not), so the complaint no longer insists on a directory row.
alter table public.complaints drop constraint if exists complaints_dealer_code_fkey;

create table public.complaint_lines (
  id uuid primary key default gen_random_uuid(),
  complaint_id uuid not null references public.complaints (id) on delete cascade,
  invoice_no text not null,
  invoice_date date,
  item_code text not null default '',
  item_name text,
  brand text,
  thickness numeric(10, 2),
  length_m numeric(10, 4),
  width_m numeric(10, 4),
  qty_supplied numeric(18, 3),
  uom_code text,
  created_at timestamptz not null default now()
);

create unique index uq_complaint_lines_key
  on public.complaint_lines (
    complaint_id, invoice_no, coalesce(invoice_date, date '0001-01-01'),
    item_code, coalesce(thickness, -1), coalesce(length_m, -1), coalesce(width_m, -1)
  );
create index idx_complaint_lines_invoice on public.complaint_lines (invoice_no);

alter table public.complaint_lines enable row level security;

create policy "complaint_lines_select"
  on public.complaint_lines for select
  to authenticated
  using (public.can_manage_complaints());

grant select on public.complaint_lines to authenticated;

-- Selling branches the signed-in person may file for: their own branch if an
-- Employee is tied to one, otherwise all of them.
create function public.complaint_branches()
returns table (name text, zone text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  own_branch text;
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  select b.name into own_branch
  from public.profiles p
  join public.selling_branches b on b.id = p.selling_branch_id
  where p.id = auth.uid() and p.role = 'ADMIN';

  return query
  select b.name, b.zone
  from public.selling_branches b
  where own_branch is null or b.name = own_branch
  order by b.name;
end;
$$;

-- Dealers with sales in one selling branch.
drop function public.complaint_dealers();
create function public.complaint_dealers(p_branch text)
returns table (customer_code text, customer_name text, zone text, selling_branch text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  own_branch text;
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  select b.name into own_branch
  from public.profiles p
  join public.selling_branches b on b.id = p.selling_branch_id
  where p.id = auth.uid() and p.role = 'ADMIN';
  if own_branch is not null and p_branch is distinct from own_branch then
    raise exception 'You can only file complaints for your own selling branch.';
  end if;

  return query
  select s.customer_code,
         coalesce(max(s.customer_name), max(d.customer_name), s.customer_code),
         max(s.zone),
         p_branch
  from public.dealer_sales s
  left join public.dealer_directory d on d.customer_code = s.customer_code
  where s.selling_branch = p_branch and s.customer_code is not null
  group by s.customer_code
  order by 2;
end;
$$;

-- Product lines of one invoice: one row per item + thickness + size, with the
-- quantity supplied. line_key identifies the row inside the invoice.
drop function public.complaint_invoice_lines(text, text);
create function public.complaint_invoice_lines(p_dealer_code text, p_document_number text)
returns table (
  line_key text, document_date date, item_code text, item_name text, brand text,
  thickness numeric, length_m numeric, width_m numeric, quantity numeric, uom_code text
)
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
  select concat_ws('|', coalesce(s.item_code, ''), coalesce(s.thickness::text, ''),
                        coalesce(s.length_name::text, ''), coalesce(s.width_name::text, '')),
         max(s.document_date), coalesce(s.item_code, ''), max(s.item_name), max(s.brand),
         s.thickness, s.length_name, s.width_name, sum(s.quantity_pcs), max(s.uom_code)
  from public.dealer_sales s
  where s.customer_code = p_dealer_code and s.document_number = p_document_number
  group by coalesce(s.item_code, ''), s.thickness, s.length_name, s.width_name
  having coalesce(sum(s.quantity_pcs), 0) > 0
  order by max(s.item_name), s.thickness, s.length_name;
end;
$$;

-- Registers a complaint. The browser uploads the files first, to <id>/, then
-- calls this with the same id. Product lines arrive as `line_keys`; the rows
-- themselves are read back from dealer_sales, never taken from the browser.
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
  photos text[];
  extras text[];
  keys text[];
  dealer_row record;
  own_branch text;
  branch text;
  filer text;
  chosen jsonb;
  inv_date date;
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
  select b.name into own_branch
  from public.profiles pr
  join public.selling_branches b on b.id = pr.selling_branch_id
  where pr.id = auth.uid() and pr.role = 'ADMIN';
  if own_branch is not null and own_branch <> sell_branch then
    raise exception 'You can only file complaints for your own selling branch.';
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

  if org = 'END_CUSTOMER'
     and (length(trim(coalesce(complaint ->> 'customer_name', ''))) = 0
          or coalesce(complaint ->> 'customer_mobile', '') !~ '^[6-9][0-9]{9}$') then
    raise exception 'Enter the customer name and a 10-digit mobile number.';
  end if;

  select array(select jsonb_array_elements_text(coalesce(complaint -> 'line_keys', '[]'::jsonb))) into keys;
  select jsonb_agg(
           jsonb_build_object(
             'item_name', l.item_name, 'brand', l.brand, 'quantity', l.quantity, 'uom', l.uom_code,
             'item_code', l.item_code, 'thickness', l.thickness, 'length_m', l.length_m, 'width_m', l.width_m
           ) order by l.item_name),
         max(l.document_date)
    into chosen, inv_date
  from public.complaint_invoice_lines(code, inv_no) l
  where l.line_key = any (keys);
  if chosen is null then
    raise exception 'Select at least one product line from the invoice.';
  end if;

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
    installation_context, remarks, invoice_path, photo_paths, extra_paths, filed_by_name
  )
  values (
    new_id, no, org, dealer_row.customer_code, coalesce(dealer_row.customer_name, dealer_row.customer_code), branch, sell_branch,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_name') end,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_mobile') end,
    inv_no, inv_date, chosen,
    (complaint ->> 'amount')::numeric,
    nullif(trim(coalesce(complaint ->> 'installation_context', '')), ''),
    nullif(trim(coalesce(complaint ->> 'remarks', '')), ''),
    complaint ->> 'invoice_path', photos, extras, filer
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

revoke all on function public.complaint_branches() from public;
revoke all on function public.complaint_dealers(text) from public;
revoke all on function public.complaint_invoice_lines(text, text) from public;
grant execute on function public.complaint_branches() to authenticated;
grant execute on function public.complaint_dealers(text) to authenticated;
grant execute on function public.complaint_invoice_lines(text, text) to authenticated;
