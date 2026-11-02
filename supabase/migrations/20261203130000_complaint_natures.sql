-- Nature of complaint: the Primary / Secondary Nature dropdown on the complaint form
-- (Dealer and End-Customer) is read from this table, not written into the code.
--
--   code                       short fixed code (NAT-001 ...), never shown to the filer
--   name                       what the filer sees and what is saved on the complaint line
--   is_active                  on / off. Off hides the name from the dropdown. Complaints
--                              already filed keep the saved text.
--   needs_termite_certificate  true = an End-Customer complaint with this nature must carry the
--                              termite certificate (only BORER PROBLEMS and TERMITE).
--                              false = no certificate needed (all the others)
--   sort_order                 order in the dropdown
--
-- The team notes beside each name in the source list (factory, not factory, ntd, a
-- person's name) are not stored.

create table if not exists public.complaint_natures (
  id bigint generated always as identity primary key,
  code text not null unique,
  name text not null unique check (length(btrim(name)) > 0),
  is_active boolean not null default true,
  needs_termite_certificate boolean not null default false,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

drop trigger if exists complaint_natures_set_updated_at on public.complaint_natures;
create trigger complaint_natures_set_updated_at
  before update on public.complaint_natures
  for each row execute function public.set_updated_at();

alter table public.complaint_natures enable row level security;

-- Anyone signed in may read the list. Changes are made by a Super Admin in the database.
drop policy if exists complaint_natures_read on public.complaint_natures;
create policy complaint_natures_read on public.complaint_natures
  for select to authenticated using (true);

grant select on public.complaint_natures to authenticated;

insert into public.complaint_natures (code, name, needs_termite_certificate, sort_order) values
  ('NAT-001', 'BAD SIDE FINISHING', false, 1),
  ('NAT-002', 'BENDING PROBLEM', false, 2),
  ('NAT-003', 'BLACK SPOT', false, 3),
  ('NAT-004', 'BORER PROBLEMS', true, 4),
  ('NAT-005', 'BREAKAGE PROBLEM', false, 5),
  ('NAT-006', 'BUBBLE PROBLEM', false, 6),
  ('NAT-007', 'CHIPPING OFF', false, 7),
  ('NAT-008', 'COLOR FADED', false, 8),
  ('NAT-009', 'COLOR VARIATION', false, 9),
  ('NAT-010', 'CORE DELAMINATION', false, 10),
  ('NAT-011', 'CORE GAPS', false, 11),
  ('NAT-012', 'CORE JOINT', false, 12),
  ('NAT-013', 'CORE OVERLAP', false, 13),
  ('NAT-014', 'CORE SHORT/FACE SHORT', false, 14),
  ('NAT-015', 'CRACKS', false, 15),
  ('NAT-016', 'DARK COLOUR', false, 16),
  ('NAT-017', 'DISLOCATION OF FRAME', false, 17),
  ('NAT-018', 'FACE CRACK', false, 18),
  ('NAT-019', 'FACE CHIPPING', false, 19),
  ('NAT-020', 'FACE DEFECT', false, 20),
  ('NAT-021', 'FACE DELAMINATION', false, 21),
  ('NAT-022', 'FACE JOINT CRACK', false, 22),
  ('NAT-023', 'FACE JOINT DEFECT', false, 23),
  ('NAT-024', 'FILLER GAP', false, 24),
  ('NAT-025', 'GLUE FAILURE', false, 25),
  ('NAT-026', 'JOINT GAP', false, 26),
  ('NAT-027', 'MAJOR REPAIRS', false, 27),
  ('NAT-028', 'OVERLAPS', false, 28),
  ('NAT-029', 'PANEL SHORT', false, 29),
  ('NAT-030', 'PATCH WORK', false, 30),
  ('NAT-031', 'STEAM POCKETS', false, 31),
  ('NAT-032', 'TAPE MARK', false, 32),
  ('NAT-033', 'TERMITE', true, 33),
  ('NAT-034', 'THICKNESS VARIATION', false, 34),
  ('NAT-035', 'SANDING OFF', false, 35),
  ('NAT-036', 'SPECIFICATION MISMATCH', false, 36),
  ('NAT-037', 'ROUGH CORE', false, 37),
  ('NAT-038', 'WARPING', false, 38),
  ('NAT-039', 'WHITE SPOTS', false, 39),
  ('NAT-040', 'OTHERS', false, 40),
  ('NAT-041', 'Corner Damage', false, 41)
on conflict (code) do nothing;

notify pgrst, 'reload schema';
