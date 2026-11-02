-- Make warranty registration match the old Duro Portal
-- (duroply.com/portal/consumer_certificate.php): the same brand list and
-- terms, the same Customer Type choice, a required consumer email, an
-- optional ID proof, and GIF accepted for uploads.
--
-- A separate migration, so it is safe whether or not
-- 20261001120000_add_warranty_certificates.sql has already been applied.

-- 1. Brand list, as on the old portal ------------------------------------

-- Keep the row (and its id) where only the spelling differs.
update public.warranty_products set brand = 'Duroply'           where program = 'DURO_GUARANTEE' and brand = 'Duro Ply';
update public.warranty_products set brand = 'Duroflex'          where program = 'DURO_GUARANTEE' and brand = 'Duro Flex';
update public.warranty_products set brand = 'Duroteak'          where program = 'DURO_GUARANTEE' and brand = 'Duro Teak';
update public.warranty_products set brand = 'Durodoor'          where program = 'DURO_GUARANTEE' and brand = 'Duro Door';
update public.warranty_products set brand = 'Duro Mac Platinum' where program = 'DURO_GUARANTEE' and brand = 'Duro Macplatinum';

-- Hide every brand, then switch on only the old portal's list. Rows are not
-- deleted, because certificates already issued may point to them.
update public.warranty_products set active = false;

insert into public.warranty_products (program, brand, term_years, sort_order, active) values
  ('DURO_GUARANTEE', 'Duroply', null, 10, true),
  ('DURO_GUARANTEE', 'Duro Pumaply', null, 20, true),
  ('DURO_GUARANTEE', 'Duro Titanium', null, 30, true),
  ('DURO_GUARANTEE', 'Duro Nature''s Signature', null, 40, true),
  ('DURO_GUARANTEE', 'Duroflex', null, 50, true),
  ('DURO_GUARANTEE', 'Durobord', null, 60, true),
  ('DURO_GUARANTEE', 'Duroteak', null, 70, true),
  ('DURO_GUARANTEE', 'Durodoor', null, 80, true),
  ('DURO_GUARANTEE', 'Duro Pumaply Club', null, 90, true),
  ('DURO_GUARANTEE', 'Duro Plus', null, 100, true),
  ('DURO_GUARANTEE', 'Duro Macprime', 15, 200, true),
  ('DURO_GUARANTEE', 'Duro Techply', 21, 300, true),
  ('DURO_GUARANTEE', 'Duro Mac Platinum', 21, 310, true),
  ('DURO_GUARANTEE', 'Duro Marine', 25, 400, true),
  ('TOWER_WARRANTY', 'Tower Platinum', 18, 10, true),
  ('TOWER_WARRANTY', 'Tower Solitaire', 11, 20, true),
  ('TOWER_WARRANTY', 'Tower Board & Ply', 11, 30, true),
  ('TOWER_WARRANTY', 'Tower Door', 11, 40, true)
on conflict (program, brand) do update
  set term_years = excluded.term_years, sort_order = excluded.sort_order, active = true;

-- 2. Customer Type, and the details of that person -----------------------

alter table public.warranty_certificates
  add column customer_type text not null default 'CONSUMER'
    check (customer_type in ('CONSUMER', 'CONTRACTOR', 'ARCHITECT_INTERIOR_DESIGNER', 'SUBDEALER', 'OEM')),
  add column type_name text,
  add column type_address1 text,
  add column type_address2 text,
  add column type_address3 text,
  add column type_city text,
  add column type_state text,
  add column type_pin text,
  add column type_mobile text,
  add column type_email text;

-- For any type other than Consumer, that person's details are required.
alter table public.warranty_certificates
  add constraint warranty_type_details check (
    customer_type = 'CONSUMER'
    or (
      length(trim(coalesce(type_name, ''))) > 0
      and length(trim(coalesce(type_address1, ''))) > 0
      and length(trim(coalesce(type_city, ''))) > 0
      and length(trim(coalesce(type_state, ''))) > 0
      and type_pin ~ '^[1-9][0-9]{5}$'
      and type_mobile ~ '^[6-9][0-9]{9}$'
      and length(trim(coalesce(type_email, ''))) > 0
    )
  );

-- 3. Consumer email is required; ID proof is optional --------------------

-- NOT VALID: applies to new rows only, so older rows without an email stay.
alter table public.warranty_certificates
  add constraint warranty_email_required check (length(trim(coalesce(email, ''))) > 0) not valid;

alter table public.warranty_certificates alter column id_proof_path drop not null;

-- 4. Uploads: PDF, JPG, PNG or GIF ---------------------------------------

update storage.buckets
set allowed_mime_types = array['application/pdf', 'image/jpeg', 'image/png', 'image/gif']
where id = 'warranty-docs';

-- 5. Registration function, with the new fields ---------------------------

create or replace function public.submit_warranty_certificate(cert jsonb, product_ids uuid[])
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  code text := public.current_dealer_code();
  new_id uuid := (cert ->> 'id')::uuid;
  prog text := cert ->> 'program';
  ctype text := coalesce(nullif(cert ->> 'customer_type', ''), 'CONSUMER');
  is_consumer boolean := coalesce(nullif(cert ->> 'customer_type', ''), 'CONSUMER') = 'CONSUMER';
  inv_date date := (cert ->> 'invoice_date')::date;
  today date := (now() at time zone 'Asia/Kolkata')::date;
  id_proof text := nullif(cert ->> 'id_proof_path', '');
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
  if left(cert ->> 'invoice_path', length(folder)) <> folder
     or not exists (select 1 from storage.objects where bucket_id = 'warranty-docs' and name = cert ->> 'invoice_path') then
    raise exception 'Upload the invoice again.';
  end if;
  if id_proof is not null and (
       left(id_proof, length(folder)) <> folder
       or not exists (select 1 from storage.objects where bucket_id = 'warranty-docs' and name = id_proof)
     ) then
    raise exception 'Upload the ID proof again.';
  end if;

  insert into public.warranty_certificates (
    id, program, dealer_code, dealer_name, customer_type,
    type_name, type_address1, type_address2, type_address3, type_city, type_state, type_pin, type_mobile, type_email,
    customer_name, address1, address2, address3, city, state, pin, mobile, email,
    invoice_no, invoice_date, invoice_value, id_proof_path, invoice_path
  )
  values (
    new_id, prog, code,
    coalesce((select customer_name from public.dealer_directory where customer_code = code), code),
    ctype,
    case when is_consumer then null else trim(cert ->> 'type_name') end,
    case when is_consumer then null else trim(cert ->> 'type_address1') end,
    case when is_consumer then null else nullif(trim(coalesce(cert ->> 'type_address2', '')), '') end,
    case when is_consumer then null else nullif(trim(coalesce(cert ->> 'type_address3', '')), '') end,
    case when is_consumer then null else trim(cert ->> 'type_city') end,
    case when is_consumer then null else trim(cert ->> 'type_state') end,
    case when is_consumer then null else trim(cert ->> 'type_pin') end,
    case when is_consumer then null else trim(cert ->> 'type_mobile') end,
    case when is_consumer then null else lower(trim(cert ->> 'type_email')) end,
    trim(cert ->> 'customer_name'),
    trim(cert ->> 'address1'),
    nullif(trim(coalesce(cert ->> 'address2', '')), ''),
    nullif(trim(coalesce(cert ->> 'address3', '')), ''),
    trim(cert ->> 'city'),
    trim(cert ->> 'state'),
    trim(cert ->> 'pin'),
    trim(cert ->> 'mobile'),
    lower(trim(coalesce(cert ->> 'email', ''))),
    trim(cert ->> 'invoice_no'),
    inv_date,
    (cert ->> 'invoice_value')::numeric,
    id_proof,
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
