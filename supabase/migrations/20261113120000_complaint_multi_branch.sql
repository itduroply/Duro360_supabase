-- Complaints: more than one selling branch per person.
--
-- Until now a person was tied to one branch (profiles.selling_branch_id) or to
-- none, which meant every branch. That column also drives other screens, so it
-- stays as it is. The branches a person files complaints for now live in
-- complaint_branch_access, one row per person and branch.
--
--   no rows for a person  -> every selling branch (same as before)
--   one or more rows      -> only those branches
--   SUPERADMIN            -> always every branch
--
-- People who already had a branch on their login and the `complaints` feature
-- are copied across below, so nobody gains or loses a branch.
--
-- Needs 20261104120000_complaint_branch_dealer_lines.sql applied first.

create table if not exists public.complaint_branch_access (
  profile_id uuid not null references public.profiles (id) on delete cascade,
  selling_branch_id bigint not null references public.selling_branches (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (profile_id, selling_branch_id)
);

alter table public.complaint_branch_access enable row level security;

-- Only a Super Admin reads the table directly. Changes go through
-- complaint_set_branches() so they are saved as one step.
drop policy if exists "complaint_branch_access_select" on public.complaint_branch_access;
create policy "complaint_branch_access_select"
  on public.complaint_branch_access for select
  to authenticated
  using (exists (
    select 1 from public.profiles
    where id = auth.uid() and status = 'ACTIVE' and role = 'SUPERADMIN'
  ));

grant select on public.complaint_branch_access to authenticated;

insert into public.complaint_branch_access (profile_id, selling_branch_id)
select p.id, p.selling_branch_id
from public.profiles p
where p.role = 'ADMIN'
  and p.permissions ? 'complaints'
  and p.selling_branch_id is not null
on conflict do nothing;

-- Branch names the signed-in person may file for.
create or replace function public.complaint_allowed_branches()
returns table (branch_name text)
language sql
stable
security definer
set search_path = public
as $$
  select b.name
  from public.selling_branches b
  where public.can_manage_complaints()
    and (
      exists (select 1 from public.profiles where id = auth.uid() and role = 'SUPERADMIN')
      or not exists (select 1 from public.complaint_branch_access a where a.profile_id = auth.uid())
      or exists (
        select 1 from public.complaint_branch_access a
        where a.profile_id = auth.uid() and a.selling_branch_id = b.id
      )
    )
$$;

create or replace function public.complaint_branches()
returns table (name text, zone text)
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
  select b.name, b.zone
  from public.selling_branches b
  where b.name in (select a.branch_name from public.complaint_allowed_branches() a)
  order by b.name;
end;
$$;

-- Dealers of one branch. The branch must be one the person may file for.
create or replace function public.complaint_dealers(p_branch text)
returns table (customer_code text, customer_name text, zone text, selling_branch text)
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
         p_branch
  from public.dealer_sales s
  left join public.dealer_directory d on d.customer_code = s.customer_code
  where s.selling_branch = p_branch and s.customer_code is not null
  group by s.customer_code
  order by 2;
end;
$$;

-- Saves the branches one person files for, as one step. An empty list means
-- every branch. Super Admin only.
create or replace function public.complaint_set_branches(p_profile uuid, p_branch_ids bigint[])
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.profiles
    where id = auth.uid() and status = 'ACTIVE' and role = 'SUPERADMIN'
  ) then
    raise exception 'Only a Super Admin can assign selling branches.';
  end if;
  if not exists (select 1 from public.profiles where id = p_profile) then
    raise exception 'That person was not found.';
  end if;
  if exists (
    select 1 from unnest(coalesce(p_branch_ids, '{}'::bigint[])) as x(id)
    where not exists (select 1 from public.selling_branches b where b.id = x.id)
  ) then
    raise exception 'One of the selling branches does not exist.';
  end if;

  delete from public.complaint_branch_access where profile_id = p_profile;
  insert into public.complaint_branch_access (profile_id, selling_branch_id)
  select p_profile, x.id from unnest(coalesce(p_branch_ids, '{}'::bigint[])) as x(id)
  on conflict do nothing;
end;
$$;

revoke all on function public.complaint_allowed_branches() from public;
revoke all on function public.complaint_branches() from public;
revoke all on function public.complaint_dealers(text) from public;
revoke all on function public.complaint_set_branches(uuid, bigint[]) from public;
grant execute on function public.complaint_allowed_branches() to authenticated;
grant execute on function public.complaint_branches() to authenticated;
grant execute on function public.complaint_dealers(text) to authenticated;
grant execute on function public.complaint_set_branches(uuid, bigint[]) to authenticated;

-- Registers a complaint. Same as before, except the branch check now uses the
-- branches assigned in complaint_branch_access.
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

revoke all on function public.file_complaint(jsonb) from public;
grant execute on function public.file_complaint(jsonb) to authenticated;
