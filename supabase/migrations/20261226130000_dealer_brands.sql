-- Dealer brands: which brand each dealer sells.
-- Source: dealer_brands_NewDev.xlsx, saved as dealer_brands_import.csv.
--
-- Columns: brand_id, brand_name, dealer_code, dealer_name, active.
--   brand_id, brand_name   from brand_master
--   dealer_code            SAP dealer code from the Excel
--   dealer_name            from the Excel; if blank, from dealer_directory
--   active                 DEALER_ACTIVE from the Excel (Y = true, N = false)
--
-- Steps
--   PART 1  create the tables (run once)
--   (CSV)   import dealer_brands_import.csv into dealer_brands_import
--   PART 2  load dealer_brands (run in a NEW query, without PART 1)
--   PART 3  checks


-- ===================== PART 1: create tables (run once) =====================

create table public.dealer_brands_import (
  brand text,
  g_w text,
  money_back_x text,
  years text,
  dealer_code text,
  dealer_name text,
  dealer_active text,
  old_dealer_code text
);
alter table public.dealer_brands_import enable row level security;

create table public.dealer_brands (
  id bigint generated always as identity primary key,
  brand_id bigint not null references public.brand_master(id),
  brand_name text not null,
  dealer_code text not null,
  dealer_name text,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (brand_id, dealer_code)
);
create index dealer_brands_dealer_code_idx on public.dealer_brands (dealer_code);

alter table public.dealer_brands enable row level security;
create policy "dealer_brands_select"
  on public.dealer_brands for select
  to authenticated
  using (true);


-- ===================== PART 2: load (after the CSV import) =====================
-- Rows left out:
--   * dealer_code '#N/A' (393 rows; the name column holds a region, not a dealer)
--   * DURO PUMAPLY CLUB (not in brand_master)

insert into public.dealer_brands (brand_id, brand_name, dealer_code, dealer_name, active)
select distinct on (bm.id, trim(i.dealer_code))
  bm.id,
  bm.brand_name,
  trim(i.dealer_code),
  coalesce(nullif(trim(i.dealer_name), ''), dd.customer_name),
  upper(trim(i.dealer_active)) = 'Y'
from public.dealer_brands_import i
join (values
  ('DUROPLY',                 'Duroply'),
  ('DURO PUMAPLY',            'Duro Pumaply'),
  ('DURO TITANIUM',           'Duro Titanium'),
  ('DURO NATURE''S SIGNATURE','Duro Nature''s Signature'),
  ('DUROFLEX',                'Duro Flex'),
  ('DUROBORD',                'Durobord'),
  ('DUROTEAK',                'Duro Teak'),
  ('DURODOOR',                'Duro Door - Flush Door'),
  ('DURODERBY',               'Duro Derby'),
  ('DURO TECHPLY',            'Duro Techply'),
  ('DURO MACPRIME',           'Duro Macprime'),
  ('DURO MAC PLATINUM',       'Duro Macplatinum'),
  ('DURO MAC',                'Duro Mac'),
  ('DURO MARINE',             'Duro Marine'),
  ('DURO PLUS',               'Duro Plus'),
  ('TOWER BOARD & PLY',       'Tower Board & Ply'),
  ('TOWER DOOR',              'Tower Door'),
  ('TOWER PLATINIUM',         'Tower Platinum'),
  ('TOWER PRIME',             'Tower Prime'),
  ('TOWER SOLITAIRE',         'Tower Solitare'),
  ('TOWER - HMR',             'Tower Prime - HMR')
) as map(excel_name, brand_name)
  on upper(trim(i.brand)) = map.excel_name
join public.brand_master bm on bm.brand_name = map.brand_name
left join public.dealer_directory dd on dd.customer_code = trim(i.dealer_code)
where nullif(trim(i.dealer_code), '') is not null
  and trim(i.dealer_code) <> '#N/A'
order by bm.id, trim(i.dealer_code)
on conflict (brand_id, dealer_code) do nothing;

select count(*) total,
       count(*) filter (where active) active_rows,
       count(*) filter (where dealer_name is null) no_name
from public.dealer_brands;


-- ===================== PART 3: checks =====================
-- Rows per brand:
--   select brand_name, count(*) from public.dealer_brands group by 1 order by 1;
-- One dealer's brands:
--   select * from public.dealer_brands where dealer_code = 'CA0181';
