-- 1. Complaint number is now <branch code>-<financial year>-<running serial>, e.g. E0-26-1.
--    Branch code is selling_branches.code of the selling branch; the serial restarts at 1 for each
--    branch in each financial year (April to March). Existing complaint numbers are not changed.
-- 2. Filing a complaint needs at least 1 site photograph (it was 3).
-- 3. While editing, only the person who filed the complaint can add a product.
-- Everything else in file_complaint and complaint_update is unchanged
-- (20261203150000_complaint_min_photos.sql, 20261202150000_complaint_add_lines.sql).

create table if not exists public.complaint_no_counter (
  branch_code text not null,
  fy text not null,
  last_serial integer not null default 0,
  primary key (branch_code, fy)
);
alter table public.complaint_no_counter enable row level security;
-- No policy on purpose: only file_complaint writes it.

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

  -- Complaint number: <branch code>-<financial year>-<running serial>, e.g. E0-26-1.
  -- The financial year is the two digits of the year it starts in (April 2026 to March 2027 = 26).
  -- The serial runs on from 1 for each branch in each financial year (April to March).
  select coalesce(nullif(trim(sb.code), ''), 'NA') into b_code from public.selling_branches sb where sb.name = sell_branch;
  fy_start := case when extract(month from now() at time zone 'Asia/Kolkata') >= 4
                   then extract(year from now() at time zone 'Asia/Kolkata')::integer
                   else extract(year from now() at time zone 'Asia/Kolkata')::integer - 1 end;
  fy_txt := lpad((fy_start % 100)::text, 2, '0');
  insert into public.complaint_no_counter as n (branch_code, fy, last_serial)
  values (b_code, fy_txt, 1)
  on conflict on constraint complaint_no_counter_pkey do update set last_serial = n.last_serial + 1
  returning last_serial into ser_no;
  no := b_code || '-' || fy_txt || '-' || ser_no::text;

  insert into public.complaints (
    id, complaint_no, origin, dealer_code, dealer_name, branch_name, selling_branch,
    customer_name, customer_mobile, lead_number, invoice_no, invoice_date, lines, amount,
    installation_context, remarks, invoice_path, photo_paths, extra_paths, filed_by_name,
    complaint_date, dealer_mobile, dealer_email, physical_visit, physical_visit_date, manufacturing_factory
  )
  values (
    new_id, no, org, dealer_row.customer_code, coalesce(dealer_row.customer_name, dealer_row.customer_code), branch, sell_branch,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_name') end,
    case when org = 'END_CUSTOMER' then trim(complaint ->> 'customer_mobile') end,
    case when org = 'END_CUSTOMER' then nullif(trim(coalesce(complaint ->> 'lead_number', '')), '') end,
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

create or replace function public.complaint_update(p_id uuid, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.complaints%rowtype;
  rights jsonb := public.complaint_edit_rights(p_id);
  editor text;
  today date := (now() at time zone 'Asia/Kolkata')::date;
  folder text := p_id::text || '/';
  new_amount numeric := coalesce((p ->> 'amount')::numeric, 0);
  new_remarks text := nullif(trim(coalesce(p ->> 'remarks', '')), '');
  new_visit boolean := coalesce((p ->> 'physical_visit')::boolean, false);
  new_visit_date date := nullif(p ->> 'physical_visit_date', '')::date;
  new_invoice text := p ->> 'invoice_path';
  new_photos text[];
  new_extras text[];
  new_lines jsonb;
  line_changes jsonb := '[]'::jsonb;
  changes jsonb := '{}'::jsonb;
  d record;
  al record;
  old_line jsonb;
  merged jsonb;
  new_line jsonb;
  added_keys text[] := '{}';
  added_changes jsonb := '[]'::jsonb;
  i integer;
  q numeric;
  nat1 text;
  nat2 text;
  f text;
begin
  if not coalesce((rights ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once the Complaint Coordinator has reviewed it.';
  end if;

  select * into c from public.complaints where id = p_id for update;
  rights := public.complaint_edit_rights(p_id);
  if not coalesce((rights ->> 'canEditComplaint')::boolean, false) then
    raise exception 'This complaint can no longer be edited. It is locked once the Complaint Coordinator has reviewed it.';
  end if;

  select name into editor from public.profiles where id = auth.uid();

  if new_amount <= 0 then
    raise exception 'Enter the complaint amount.';
  end if;
  if new_visit then
    if new_visit_date is null then raise exception 'Enter the physical visit date.'; end if;
    if new_visit_date > today then raise exception 'The physical visit date cannot be in the future.'; end if;
  else
    new_visit_date := null;
  end if;

  select array(select jsonb_array_elements_text(coalesce(p -> 'photo_paths', '[]'::jsonb))) into new_photos;
  select array(select jsonb_array_elements_text(coalesce(p -> 'extra_paths', '[]'::jsonb))) into new_extras;
  if cardinality(new_photos) = 0 then
    raise exception 'Attach at least one site photograph.';
  end if;
  foreach f in array (array[new_invoice] || new_photos || new_extras) loop
    if f is null
       or left(f, length(folder)) <> folder
       or not exists (select 1 from storage.objects where bucket_id = 'complaint-docs' and name = f) then
      raise exception 'Upload the files again.';
    end if;
  end loop;

  new_lines := c.lines;
  for d in
    select * from jsonb_to_recordset(coalesce(p -> 'line_defects', '[]'::jsonb))
      as x(idx integer, qty_defective numeric, primary_nature text, secondary_nature text)
  loop
    i := d.idx;
    if i is null or i < 0 or i >= jsonb_array_length(c.lines) then
      raise exception 'A product line was not found.';
    end if;
    old_line := c.lines -> i;
    q := d.qty_defective;
    nat1 := nullif(trim(coalesce(d.primary_nature, '')), '');
    nat2 := nullif(trim(coalesce(d.secondary_nature, '')), '');
    if q is null or q <= 0 or q <> trunc(q) then
      raise exception 'Enter a whole defective quantity above zero on every product line.';
    end if;
    if (old_line ->> 'quantity') is not null and q > (old_line ->> 'quantity')::numeric then
      raise exception 'Defective quantity cannot be more than the quantity supplied.';
    end if;
    if nat1 is null then
      raise exception 'Select the primary nature on every product line.';
    end if;
    merged := old_line || jsonb_build_object('qty_defective', q, 'primary_nature', nat1, 'secondary_nature', nat2);
    new_lines := jsonb_set(new_lines, array[i::text], merged);
    if merged is distinct from old_line then
      line_changes := line_changes || jsonb_build_array(jsonb_build_object(
        'item', old_line ->> 'item_name',
        'qty_defective', jsonb_build_object('from', old_line -> 'qty_defective', 'to', q),
        'primary_nature', jsonb_build_object('from', old_line -> 'primary_nature', 'to', nat1),
        'secondary_nature', jsonb_build_object('from', old_line -> 'secondary_nature', 'to', nat2)));
    end if;
  end loop;

  -- Only the person who filed the complaint may add a product. The Coordinator and the
  -- reporting manager may edit the rest, but not add products.
  if jsonb_array_length(coalesce(p -> 'add_lines', '[]'::jsonb)) > 0 and c.filed_by is distinct from auth.uid() then
    raise exception 'Only the person who filed the complaint can add a product.';
  end if;

  -- Product lines added from the same invoice. The row is read from dealer_sales.
  for d in
    select * from jsonb_to_recordset(coalesce(p -> 'add_lines', '[]'::jsonb))
      as x(line_key text, qty_defective numeric, primary_nature text, secondary_nature text)
  loop
    if d.line_key is null or d.line_key = any (added_keys) then
      raise exception 'The same product line was added twice.';
    end if;
    select * into al from public.complaint_addable_lines(p_id) a where a.line_key = d.line_key;
    if not found then
      raise exception 'That product line is not on this invoice, or it is already in the complaint.';
    end if;
    q := d.qty_defective;
    nat1 := nullif(trim(coalesce(d.primary_nature, '')), '');
    nat2 := nullif(trim(coalesce(d.secondary_nature, '')), '');
    if q is null or q <= 0 or q <> trunc(q) then
      raise exception 'Enter a whole defective quantity above zero on every product line.';
    end if;
    if al.quantity is not null and q > al.quantity then
      raise exception 'Defective quantity cannot be more than the quantity supplied.';
    end if;
    if nat1 is null then
      raise exception 'Select the primary nature on every product line.';
    end if;
    new_line := jsonb_build_object(
      'item_name', al.item_name, 'brand', al.brand, 'quantity', al.quantity, 'uom', al.uom_code,
      'item_code', al.item_code, 'thickness', al.thickness, 'length_m', al.length_m, 'width_m', al.width_m,
      'qty_defective', q, 'primary_nature', nat1, 'secondary_nature', nat2);
    new_lines := new_lines || jsonb_build_array(new_line);
    insert into public.complaint_lines (
      complaint_id, invoice_no, invoice_date, item_code, item_name, brand,
      thickness, length_m, width_m, qty_supplied, uom_code
    )
    values (
      c.id, c.invoice_no, c.invoice_date, al.item_code, al.item_name, al.brand,
      al.thickness, al.length_m, al.width_m, al.quantity, al.uom_code
    );
    added_keys := added_keys || d.line_key;
    added_changes := added_changes || jsonb_build_array(jsonb_build_object(
      'item', al.item_name, 'qty_defective', q, 'primary_nature', nat1, 'secondary_nature', nat2));
  end loop;

  if new_amount is distinct from c.amount then
    changes := changes || jsonb_build_object('amount', jsonb_build_object('from', c.amount, 'to', new_amount));
  end if;
  if new_remarks is distinct from c.remarks then
    changes := changes || jsonb_build_object('remarks', jsonb_build_object('from', c.remarks, 'to', new_remarks));
  end if;
  if new_visit is distinct from c.physical_visit or new_visit_date is distinct from c.physical_visit_date then
    changes := changes || jsonb_build_object('physical_visit', jsonb_build_object(
      'from', jsonb_build_object('visit', c.physical_visit, 'date', c.physical_visit_date),
      'to', jsonb_build_object('visit', new_visit, 'date', new_visit_date)));
  end if;
  if jsonb_array_length(line_changes) > 0 then
    changes := changes || jsonb_build_object('lines', line_changes);
  end if;
  if jsonb_array_length(added_changes) > 0 then
    changes := changes || jsonb_build_object('lines_added', added_changes);
  end if;
  if new_invoice is distinct from c.invoice_path then
    changes := changes || jsonb_build_object('invoice_copy', 'replaced');
  end if;
  if new_photos is distinct from c.photo_paths then
    changes := changes || jsonb_build_object('photos', jsonb_build_object('from', cardinality(c.photo_paths), 'to', cardinality(new_photos)));
  end if;
  if new_extras is distinct from c.extra_paths then
    changes := changes || jsonb_build_object('documents', jsonb_build_object('from', cardinality(c.extra_paths), 'to', cardinality(new_extras)));
  end if;

  if changes = '{}'::jsonb then
    return jsonb_build_object('changed', false, 'complaintNo', c.complaint_no, 'version', c.version);
  end if;

  update public.complaints
  set amount = new_amount,
      remarks = new_remarks,
      physical_visit = new_visit,
      physical_visit_date = new_visit_date,
      lines = new_lines,
      invoice_path = new_invoice,
      photo_paths = new_photos,
      extra_paths = new_extras,
      version = version + 1,
      edited_at = now(),
      edited_by_name = editor
  where id = c.id;

  insert into public.complaint_edit_log (complaint_id, kind, editor_id, editor_name, version, changes)
  values (c.id, 'COMPLAINT', auth.uid(), editor, c.version + 1, changes);

  return (
    select jsonb_build_object(
      'changed', true, 'complaintNo', x.complaint_no, 'version', x.version, 'status', x.status,
      'waitingOn', x.current_approver_name, 'rerouted', false)
    from public.complaints x where x.id = c.id
  );
end;
$$;
revoke all on function public.complaint_update(uuid, jsonb) from public;
grant execute on function public.complaint_update(uuid, jsonb) to authenticated;
