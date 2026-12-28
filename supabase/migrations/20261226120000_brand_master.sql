-- Brand master: one row per brand, with its brand group, guarantee or
-- warranty term, money back policy and active flag.
--
-- Rules kept by the check constraint below:
--   Duro  brands carry a Guarantee.
--   Tower brands carry a Warranty and have no money back policy.
--
-- Source list notes (TO CONFIRM with the brand team):
--   * S.N. 5 was missing in the source list.
--   * S.N. 21 and 22 were the same row ("Tower Board & Ply", 11 Years
--     Warranty). It is seeded once.
--   * Duro HDMMR is "1X Money Back"; every other Duro brand is
--     "3X Money Back Policy".
--   * "Tower Solitare" is spelled as in the source list.

create table public.brand_master (
  id bigint generated always as identity primary key,
  brand_name text not null unique,
  brand_group text not null check (brand_group in ('Duro', 'Tower')),
  warranty_guarantee text not null,
  active boolean not null default true,
  money_back text,               -- null = NA
  created_at timestamptz not null default now(),
  constraint brand_master_group_terms check (
    (brand_group = 'Duro'  and warranty_guarantee like '%Guarantee')
    or
    (brand_group = 'Tower' and warranty_guarantee like '%Warranty' and money_back is null)
  )
);

insert into public.brand_master (brand_name, brand_group, warranty_guarantee, active, money_back) values
  ('Duro Titanium',           'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Derby',              'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Pumaply',            'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Durobord',                'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Plus',               'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Door - Flush Door',  'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duroply',                 'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Flex',               'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Nature''s Signature','Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Teak',               'Duro',  'Lifetime Guarantee', true, '3X Money Back Policy'),
  ('Duro Marine',             'Duro',  '25 Years Guarantee', true, '3X Money Back Policy'),
  ('Duro Techply',            'Duro',  '21 Years Guarantee', true, '3X Money Back Policy'),
  ('Duro Techply - Door',     'Duro',  '21 Years Guarantee', true, '3X Money Back Policy'),
  ('Duro Macplatinum',        'Duro',  '21 Years Guarantee', true, '3X Money Back Policy'),
  ('Duro Macprime',           'Duro',  '15 Years Guarantee', true, '3X Money Back Policy'),
  ('Duro HDMMR',              'Duro',  '15 Years Guarantee', true, '1X Money Back'),
  ('Duro Mac',                'Duro',  '11 Years Guarantee', true, '3X Money Back Policy'),
  ('Duro MacDoor',            'Duro',  '11 Years Guarantee', true, '3X Money Back Policy'),
  ('Tower Board & Ply (710)', 'Tower', '11 Years Warranty',  true, null),
  ('Tower Board & Ply',       'Tower', '11 Years Warranty',  true, null),
  ('Tower Door',              'Tower', '11 Years Warranty',  true, null),
  ('Tower Solitare',          'Tower', '11 Years Warranty',  true, null),
  ('Tower Platinum',          'Tower', '18 Years Warranty',  true, null),
  ('Tower Prime',             'Tower', '15 Years Warranty',  true, null),
  ('Tower Prime - HMR',       'Tower', '15 Years Warranty',  true, null);

alter table public.brand_master enable row level security;

-- Everyone signed in can read. Writes are done in the Supabase SQL editor.
create policy "brand_master_select"
  on public.brand_master for select
  to authenticated
  using (true);
