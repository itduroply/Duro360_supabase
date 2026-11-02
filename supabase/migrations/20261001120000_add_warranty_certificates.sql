-- Duro Guarantee and Tower Warranty certificates, as set out in the
-- "DURO GUARANTEE manual".
--
--   Dealer registers a purchase on the Dealer Portal
--     (src/pages/DealerPortal/IssueCertificate.jsx)
--   -> row is PENDING, with no serial number
--   -> Duro team checks it on the Console (src/pages/Warranty/WarrantyPage.jsx)
--   -> approve gives it a serial number and makes it ISSUED; only then can it
--      be printed and handed to the customer. A certificate with no serial
--      number is invalid (manual, Annexure A, term 16).
--
-- The two programs are not the same product and must never be mixed:
--   DURO_GUARANTEE  insect attack (termite and borer). Settlement: 3 x value
--                   of the infested material or the furniture value,
--                   whichever is lower.
--   TOWER_WARRANTY  manufacturing defects only. Replacement of the damaged
--                   material only, no money, insect damage NOT covered.
--
-- Browsers only read these tables. Every write goes through the functions
-- below, which do their own checks (1-month window, brand belongs to the
-- program, who may approve).

create table public.warranty_products (
  id uuid primary key default gen_random_uuid(),
  program text not null check (program in ('DURO_GUARANTEE', 'TOWER_WARRANTY')),
  brand text not null,
  -- null = Lifetime ("as long as the product is in use").
  term_years integer check (term_years is null or term_years > 0),
  sort_order integer not null default 0,
  active boolean not null default true,
  unique (program, brand)
);

-- Brand terms from the manual's tables (pages 1-2).
-- TO CONFIRM with the brand team before go-live:
--   * Duro Techply is listed under both Lifetime and 21 Years. It is seeded
--     once, at 21 Years, the smaller promise, until the correct band is known.
--   * The manual's Tower screen also shows "Tower Solitaire", which is not in
--     the Tower table. It is not seeded.
insert into public.warranty_products (program, brand, term_years, sort_order) values
  ('DURO_GUARANTEE', 'Duro Titanium', null, 10),
  ('DURO_GUARANTEE', 'Duro Pumaply', null, 20),
  ('DURO_GUARANTEE', 'Duro Derby', null, 30),
  ('DURO_GUARANTEE', 'Durobord', null, 40),
  ('DURO_GUARANTEE', 'Duro Ply', null, 50),
  ('DURO_GUARANTEE', 'Duro Flex', null, 60),
  ('DURO_GUARANTEE', 'Duro Teak', null, 70),
  ('DURO_GUARANTEE', 'Duro Nature''s Signature', null, 80),
  ('DURO_GUARANTEE', 'Duro Door', null, 90),
  ('DURO_GUARANTEE', 'Duro Door Lites', null, 100),
  ('DURO_GUARANTEE', 'Duro Plus', null, 110),
  ('DURO_GUARANTEE', 'Duro Marine', 25, 200),
  ('DURO_GUARANTEE', 'Duro Techply', 21, 300),
  ('DURO_GUARANTEE', 'Duro Macplatinum', 21, 310),
  ('DURO_GUARANTEE', 'Duro Techply Door', 21, 320),
  ('DURO_GUARANTEE', 'Duro Macprime', 15, 400),
  ('TOWER_WARRANTY', 'Tower Platinum', 18, 10),
  ('TOWER_WARRANTY', 'Tower Prime', 15, 20),
  ('TOWER_WARRANTY', 'Tower Board & Ply', 11, 30),
  ('TOWER_WARRANTY', 'Tower Door', 11, 40),
  ('TOWER_WARRANTY', 'Tower Techply', 11, 50);

-- One row per invoice per program. An invoice with both Duro and Tower
-- products gets two certificates.
create table public.warranty_certificates (
  id uuid primary key default gen_random_uuid(),
  program text not null check (program in ('DURO_GUARANTEE', 'TOWER_WARRANTY')),
  dealer_code text not null references public.dealer_directory (customer_code),
  -- Copied at registration, so the certificate keeps the name it was issued under.
  dealer_name text not null,

  customer_name text not null check (length(trim(customer_name)) > 0),
  address1 text not null check (length(trim(address1)) > 0),
  address2 text,
  address3 text,
  city text not null check (length(trim(city)) > 0),
  state text not null check (length(trim(state)) > 0),
  pin text not null check (pin ~ '^[1-9][0-9]{5}$'),
  mobile text not null check (mobile ~ '^[6-9][0-9]{9}$'),
  email text,

  invoice_no text not null check (length(trim(invoice_no)) > 0),
  invoice_date date not null,
  -- Rupees (not Rs Lacs): value of the program's products on the invoice, before tax.
  invoice_value numeric(14, 2) not null check (invoice_value > 0),

  -- Paths in the private `warranty-docs` bucket: <dealer_code>/<id>/<file>.
  id_proof_path text not null,
  invoice_path text not null,

  status text not null default 'PENDING' check (status in ('PENDING', 'ISSUED', 'REJECTED')),
  serial_no text unique,
  reject_reason text,
  reviewed_by uuid references public.profiles (id) on delete set null,
  reviewed_at timestamptz,

  created_by uuid references public.profiles (id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint warranty_serial_when_issued check ((status = 'ISSUED') = (serial_no is not null)),
  constraint warranty_reason_when_rejected check (status <> 'REJECTED' or reject_reason is not null)
);

-- The same invoice cannot be registered twice for the same program.
create unique index uq_warranty_certificates_invoice
  on public.warranty_certificates (dealer_code, program, upper(trim(invoice_no)));
create index idx_warranty_certificates_status on public.warranty_certificates (status, created_at desc);

create trigger warranty_certificates_set_updated_at
  before update on public.warranty_certificates
  for each row execute function public.set_updated_at();

-- Brands on a certificate. brand and term_years are copied from
-- warranty_products at registration, so a later change to a brand's term
-- never changes a certificate already given to a customer.
create table public.warranty_certificate_items (
  certificate_id uuid not null references public.warranty_certificates (id) on delete cascade,
  product_id uuid not null references public.warranty_products (id),
  brand text not null,
  term_years integer,
  primary key (certificate_id, product_id)
);

-- Serial numbers: DG-2026-000001 (Duro Guarantee), TW-2026-000001 (Tower Warranty).
create sequence public.duro_guarantee_serial_seq;
create sequence public.tower_warranty_serial_seq;

-- True for a SUPERADMIN, or an ADMIN (Employees included) granted the
-- `warranty` feature. Same shape as can_manage_schemes().
create function public.can_manage_warranty()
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
      and (role = 'SUPERADMIN' or (role = 'ADMIN' and permissions ? 'warranty'))
  )
$$;

revoke all on function public.can_manage_warranty() from public;
grant execute on function public.can_manage_warranty() to authenticated;

alter table public.warranty_products enable row level security;
alter table public.warranty_certificates enable row level security;
alter table public.warranty_certificate_items enable row level security;

create policy "warranty_products_select"
  on public.warranty_products for select
  to authenticated
  using (true);

create policy "warranty_certificates_select"
  on public.warranty_certificates for select
  to authenticated
  using (public.can_manage_warranty() or dealer_code = public.current_dealer_code());

create policy "warranty_certificate_items_select"
  on public.warranty_certificate_items for select
  to authenticated
  using (
    exists (
      select 1 from public.warranty_certificates c
      where c.id = certificate_id
        and (public.can_manage_warranty() or c.dealer_code = public.current_dealer_code())
    )
  );

-- Private bucket for the customer ID proof and the invoice. A Dealer can
-- upload into, and read, only its own <dealer_code>/ folder.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('warranty-docs', 'warranty-docs', false, 5242880, array['application/pdf', 'image/jpeg', 'image/png'])
on conflict (id) do nothing;

create policy "warranty_docs_insert_own"
  on storage.objects for insert
  to authenticated
  with check (bucket_id = 'warranty-docs' and (storage.foldername(name))[1] = public.current_dealer_code());

create policy "warranty_docs_select"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'warranty-docs'
    and ((storage.foldername(name))[1] = public.current_dealer_code() or public.can_manage_warranty())
  );

-- Dealer registers a purchase. The browser uploads both files first, to
-- <dealer_code>/<cert.id>/, then calls this with the same id.
create function public.submit_warranty_certificate(cert jsonb, product_ids uuid[])
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  code text := public.current_dealer_code();
  new_id uuid := (cert ->> 'id')::uuid;
  prog text := cert ->> 'program';
  inv_date date := (cert ->> 'invoice_date')::date;
  today date := (now() at time zone 'Asia/Kolkata')::date;
  folder text;
  wanted integer;
  found integer;
begin
  if code is null then
    raise exception 'Only a signed-in Dealer can register a purchase.';
  end if;
  if prog not in ('DURO_GUARANTEE', 'TOWER_WARRANTY') then
    raise exception 'Choose Duro Guarantee or Tower Warranty.';
  end if;
  if inv_date > today then
    raise exception 'The invoice date cannot be in the future.';
  end if;
  if inv_date < (today - interval '1 month')::date then
    raise exception 'This invoice is more than 1 month old. A purchase can be registered only within 1 month of the invoice date.';
  end if;

  select count(distinct x) into wanted from unnest(product_ids) as x;
  if wanted = 0 then
    raise exception 'Pick at least one brand.';
  end if;
  select count(*) into found
  from public.warranty_products
  where id = any (product_ids) and program = prog and active;
  if found <> wanted then
    raise exception 'One or more brands do not belong to this program.';
  end if;

  folder := code || '/' || new_id || '/';
  if left(cert ->> 'id_proof_path', length(folder)) <> folder
     or left(cert ->> 'invoice_path', length(folder)) <> folder
     or not exists (select 1 from storage.objects where bucket_id = 'warranty-docs' and name = cert ->> 'id_proof_path')
     or not exists (select 1 from storage.objects where bucket_id = 'warranty-docs' and name = cert ->> 'invoice_path') then
    raise exception 'Upload the ID proof and the invoice again.';
  end if;

  insert into public.warranty_certificates (
    id, program, dealer_code, dealer_name,
    customer_name, address1, address2, address3, city, state, pin, mobile, email,
    invoice_no, invoice_date, invoice_value, id_proof_path, invoice_path
  )
  values (
    new_id, prog, code,
    coalesce((select customer_name from public.dealer_directory where customer_code = code), code),
    trim(cert ->> 'customer_name'),
    trim(cert ->> 'address1'),
    nullif(trim(coalesce(cert ->> 'address2', '')), ''),
    nullif(trim(coalesce(cert ->> 'address3', '')), ''),
    trim(cert ->> 'city'),
    trim(cert ->> 'state'),
    trim(cert ->> 'pin'),
    trim(cert ->> 'mobile'),
    nullif(lower(trim(coalesce(cert ->> 'email', ''))), ''),
    trim(cert ->> 'invoice_no'),
    inv_date,
    (cert ->> 'invoice_value')::numeric,
    cert ->> 'id_proof_path',
    cert ->> 'invoice_path'
  );

  insert into public.warranty_certificate_items (certificate_id, product_id, brand, term_years)
  select new_id, id, brand, term_years
  from public.warranty_products
  where id = any (product_ids);

  return new_id;
exception
  when unique_violation then
    raise exception 'Invoice % is already registered for this program.', trim(cert ->> 'invoice_no');
end;
$$;

-- Duro team approves: gives the serial number and makes the certificate valid.
create function public.approve_warranty_certificate(certificate_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  prog text;
  current_status text;
  serial text;
  yr text := to_char(now() at time zone 'Asia/Kolkata', 'YYYY');
begin
  if not public.can_manage_warranty() then
    raise exception 'You do not have access to approve certificates.';
  end if;

  select program, status into prog, current_status
  from public.warranty_certificates
  where id = certificate_id
  for update;

  if current_status is null then
    raise exception 'Certificate not found.';
  end if;
  if current_status <> 'PENDING' then
    raise exception 'Only a pending certificate can be approved.';
  end if;

  serial := case prog
    when 'DURO_GUARANTEE' then 'DG-' || yr || '-' || lpad(nextval('public.duro_guarantee_serial_seq')::text, 6, '0')
    else 'TW-' || yr || '-' || lpad(nextval('public.tower_warranty_serial_seq')::text, 6, '0')
  end;

  update public.warranty_certificates
  set status = 'ISSUED', serial_no = serial, reject_reason = null, reviewed_by = auth.uid(), reviewed_at = now()
  where id = certificate_id;

  return serial;
end;
$$;

create function public.reject_warranty_certificate(certificate_id uuid, reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.can_manage_warranty() then
    raise exception 'You do not have access to reject certificates.';
  end if;
  if length(trim(coalesce(reason, ''))) = 0 then
    raise exception 'Give a reason, so the dealer knows what to fix.';
  end if;

  update public.warranty_certificates
  set status = 'REJECTED', reject_reason = trim(reason), reviewed_by = auth.uid(), reviewed_at = now()
  where id = certificate_id and status = 'PENDING';

  if not found then
    raise exception 'Only a pending certificate can be rejected.';
  end if;
end;
$$;

revoke all on function public.submit_warranty_certificate(jsonb, uuid[]) from public;
revoke all on function public.approve_warranty_certificate(uuid) from public;
revoke all on function public.reject_warranty_certificate(uuid, text) from public;
grant execute on function public.submit_warranty_certificate(jsonb, uuid[]) to authenticated;
grant execute on function public.approve_warranty_certificate(uuid) to authenticated;
grant execute on function public.reject_warranty_certificate(uuid, text) to authenticated;
