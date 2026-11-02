-- Add another product while editing: a product already in the complaint can be added again
-- for the quantity that is left (supplied on the invoice minus the defective quantity already
-- in the complaint). Example: 25 supplied, 10 in the complaint -> 15 can still be added.
--
--   complaint_addable_lines(complaint)  now returns qty_left, and lists a product while qty_left > 0.
--   complaint_update(id, p)             an added line is limited to qty_left. The total defective
--                                       quantity of one product, over all its lines, cannot pass the
--                                       quantity supplied. complaint_lines (unique per product) is
--                                       not written twice for the same product.
-- Everything else in complaint_update is as in 20261207120000_complaint_number_photos_addproduct.sql.

drop function if exists public.complaint_addable_lines(uuid);

create or replace function public.complaint_addable_lines(p_complaint uuid)
returns table (
  line_key text, item_code text, item_name text, brand text,
  thickness numeric, length_m numeric, width_m numeric, quantity numeric, uom_code text, qty_left numeric
)
language plpgsql
stable
security definer
set search_path = public
as $$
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
    from public.dealer_sales s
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
$$;
revoke all on function public.complaint_addable_lines(uuid) from public;
grant execute on function public.complaint_addable_lines(uuid) to authenticated;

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
    if al.qty_left is not null and q > al.qty_left then
      raise exception 'Defective quantity cannot be more than the quantity left (%).', al.qty_left;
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
    )
    -- One row per product (unique key). A product added again for its remaining quantity is already there.
    on conflict do nothing;
    added_keys := added_keys || d.line_key;
    added_changes := added_changes || jsonb_build_array(jsonb_build_object(
      'item', al.item_name, 'qty_defective', q, 'primary_nature', nat1, 'secondary_nature', nat2));
  end loop;

  -- All the lines of one product together cannot pass the quantity supplied.
  if exists (
    select 1 from jsonb_array_elements(new_lines) e
    group by coalesce(e ->> 'item_code', ''), (e ->> 'thickness')::numeric, (e ->> 'length_m')::numeric, (e ->> 'width_m')::numeric
    having sum(coalesce((e ->> 'qty_defective')::numeric, 0)) > max((e ->> 'quantity')::numeric)
  ) then
    raise exception 'The defective quantity of a product cannot be more than the quantity supplied, counting all its lines.';
  end if;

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

notify pgrst, 'reload schema';
