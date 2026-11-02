-- Complaints filed by the Duro team (BRD Section 11).
--
--   Employee opens Complaints on the Console -> File Complaint
--   -> picks Dealer or End-Customer origin, the dealer, one invoice and the
--      product lines in it, the complaint amount and the evidence files
--   -> the browser uploads the files to the private `complaint-docs` bucket,
--      then calls file_complaint(), which checks everything and saves one row.
--
-- Browsers only read `complaints`. Every write goes through file_complaint().
-- Invoice data is the portal's own copy (dealer_sales); nothing here talks to
-- App Launcher.

-- True for a SUPERADMIN, or an ADMIN (Employees included) granted the
-- `complaints` feature. Same shape as can_manage_warranty().
create function public.can_manage_complaints()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.profiles
    where id = auth.uid()
      and status = 'ACTIVE'
      and (role = 'SUPERADMIN' or (role = 'ADMIN' and permissions ? 'complaints'))
  )
$$;

revoke all on function public.can_manage_complaints() from public;
grant execute on function public.can_manage_complaints() to authenticated;

create sequence public.complaint_no_seq;

create table public.complaints (
  id uuid primary key default gen_random_uuid(),
  -- CMP-2026-000001
  complaint_no text not null unique,
  -- DEALER: pre-sale, defect found at the dealer before resale.
  -- END_CUSTOMER: post-sale, issue found after installation or use.
  origin text not null check (origin in ('DEALER', 'END_CUSTOMER')),

  dealer_code text not null references public.dealer_directory (customer_code),
  -- Copied at filing, so the complaint keeps the name it was filed under.
  dealer_name text not null,
  branch_name text,

  customer_name text,
  customer_mobile text check (customer_mobile is null or customer_mobile ~ '^[6-9][0-9]{9}$'),

  invoice_no text not null check (length(trim(invoice_no)) > 0),
  invoice_date date,
  -- The invoice lines the complaint is about: [{item_name, brand, quantity, uom}].
  lines jsonb not null check (jsonb_typeof(lines) = 'array' and jsonb_array_length(lines) > 0),

  -- Rupees: approximate compensation value.
  amount numeric(14, 2) not null check (amount > 0),

  installation_context text,
  remarks text,

  -- Paths in the private `complaint-docs` bucket: <id>/<file>.
  invoice_path text not null,
  photo_paths text[] not null check (cardinality(photo_paths) > 0),
  extra_paths text[] not null default '{}',

  status text not null default 'REGISTERED' check (status in ('REGISTERED', 'IN_REVIEW', 'RESOLVED', 'REJECTED')),

  filed_by uuid references public.profiles (id) on delete set null default auth.uid(),
  filed_by_name text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint complaint_customer_when_end_customer
    check (origin <> 'END_CUSTOMER' or (customer_name is not null and customer_mobile is not null))
);

create index idx_complaints_created on public.complaints (created_at desc);
create index idx_complaints_dealer on public.complaints (dealer_code, created_at desc);

create trigger complaints_set_updated_at
  before update on public.complaints
  for each row execute function public.set_updated_at();

alter table public.complaints enable row level security;

create policy "complaints_select"
  on public.complaints for select
  to authenticated
  using (public.can_manage_complaints());

grant select on public.complaints to authenticated;

-- Private bucket for invoice copies, site photographs and other documents.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'complaint-docs', 'complaint-docs', false, 10485760,
  array['application/pdf', 'image/jpeg', 'image/png', 'image/webp']
)
on conflict (id) do nothing;

create policy "complaint_docs_insert"
  on storage.objects for insert
  to authenticated
  with check (bucket_id = 'complaint-docs' and public.can_manage_complaints());

create policy "complaint_docs_select"
  on storage.objects for select
  to authenticated
  using (bucket_id = 'complaint-docs' and public.can_manage_complaints());

-- Dealers the signed-in person may file against. An Employee tied to a branch
-- sees that branch's dealers; a Super Admin, or an Employee with no branch,
-- sees all.
create function public.complaint_dealers()
returns table (customer_code text, customer_name text, zone text, selling_branch text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  branch text;
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;

  select b.name into branch
  from public.profiles p
  join public.selling_branches b on b.id = p.selling_branch_id
  where p.id = auth.uid() and p.role = 'ADMIN';

  return query
  select d.customer_code, d.customer_name, d.zone, d.selling_branch
  from public.dealer_directory d
  where branch is null or d.selling_branch = branch
  order by d.customer_name;
end;
$$;

-- Invoices of one dealer, newest first, one row per document number.
create function public.complaint_invoices(p_dealer_code text)
returns table (document_number text, document_date date, net_amount numeric)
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
  select s.document_number, max(s.document_date), sum(s.net_amount)
  from public.dealer_sales s
  where s.customer_code = p_dealer_code
    and s.document_number is not null
  group by s.document_number
  having sum(s.net_amount) > 0
  order by max(s.document_date) desc nulls last, s.document_number desc
  limit 300;
end;
$$;

-- Product lines of one invoice.
create function public.complaint_invoice_lines(p_dealer_code text, p_document_number text)
returns table (
  src_id bigint, item_name text, brand text, sub_brand_name text,
  quantity_pcs numeric, uom_code text, thickness numeric, net_amount numeric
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
  select s.src_id, s.item_name, s.brand, s.sub_brand_name,
         s.quantity_pcs, s.uom_code, s.thickness, s.net_amount
  from public.dealer_sales s
  where s.customer_code = p_dealer_code and s.document_number = p_document_number
  order by s.row_no nulls last, s.src_id;
end;
$$;

-- Registers a complaint. The browser uploads the files first, to <id>/, then
-- calls this with the same id.
create function public.file_complaint(complaint jsonb)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  new_id uuid := (complaint ->> 'id')::uuid;
  org text := complaint ->> 'origin';
  code text := complaint ->> 'dealer_code';
  folder text := (complaint ->> 'id') || '/';
  photos text[];
  extras text[];
  dealer_row record;
  branch text;
  filer text;
  no text;
  p text;
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to file complaints.';
  end if;
  if org not in ('DEALER', 'END_CUSTOMER') then
    raise exception 'Choose Dealer or End-Customer.';
  end if;

  select customer_code, customer_name into dealer_row
  from public.dealer_directory where customer_code = code;
  if dealer_row.customer_code is null then
    raise exception 'Select a dealer.';
  end if;

  if org = 'END_CUSTOMER'
     and (length(trim(coalesce(complaint ->> 'customer_name', ''))) = 0
          or coalesce(complaint ->> 'customer_mobile', '') !~ '^[6-9][0-9]{9}$') then
    raise exception 'Enter the customer name and a 10-digit mobile number.';
  end if;

  if jsonb_typeof(complaint -> 'lines') <> 'array' or jsonb_array_length(complaint -> 'lines') = 0 then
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
    id, complaint_no, origin, dealer_code, dealer_name, branch_name,
    customer_name, customer_mobile, invoice_no, invoice_date, lines, amount,
    installation_context, remarks, invoice_path, photo_paths, extra_paths, filed_by_name
  )
  values (
    new_id, no, org, dealer_row.customer_code, coalesce(dealer_row.customer_name, dealer_row.customer_code), branch,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_name') end,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_mobile') end,
    trim(complaint ->> 'invoice_no'),
    nullif(complaint ->> 'invoice_date', '')::date,
    complaint -> 'lines',
    (complaint ->> 'amount')::numeric,
    nullif(trim(coalesce(complaint ->> 'installation_context', '')), ''),
    nullif(trim(coalesce(complaint ->> 'remarks', '')), ''),
    complaint ->> 'invoice_path', photos, extras, filer
  );

  return no;
end;
$$;

revoke all on function public.complaint_dealers() from public;
revoke all on function public.complaint_invoices(text) from public;
revoke all on function public.complaint_invoice_lines(text, text) from public;
revoke all on function public.file_complaint(jsonb) from public;
grant execute on function public.complaint_dealers() to authenticated;
grant execute on function public.complaint_invoices(text) to authenticated;
grant execute on function public.complaint_invoice_lines(text, text) to authenticated;
grant execute on function public.file_complaint(jsonb) to authenticated;
