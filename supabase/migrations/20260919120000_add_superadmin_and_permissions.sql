-- Adds the SUPERADMIN role and a per-admin `permissions` list on top of the
-- ADMIN/DEALER/VENDOR roles created in 20260909005522_create_profiles.sql.
--
-- Role model:
--   SUPERADMIN -- owns every Admin Console feature; also the only role that
--                 can create ADMIN/DEALER logins and grant/revoke an ADMIN's
--                 permissions (done via the manage-users Edge Function,
--                 which is the only thing allowed to use the service role
--                 key -- see supabase/functions/manage-users/index.ts).
--   ADMIN      -- sees only the Admin Console features listed in its own
--                 `permissions` column (an array of the feature keys
--                 defined in src/config/adminFeatures.js). Dashboard is
--                 always included and isn't a togglable permission.
--   DEALER/VENDOR -- unchanged; the existing Dealer/Vendor portal.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles
  add constraint profiles_role_check check (role in ('SUPERADMIN', 'ADMIN', 'DEALER', 'VENDOR'));

alter table public.profiles
  add column if not exists permissions jsonb not null default '[]'::jsonb;

comment on column public.profiles.permissions is
  'Admin Console feature keys (see src/config/adminFeatures.js ADMIN_NAV_ITEMS) this ADMIN account has been granted by a SUPERADMIN. Ignored for SUPERADMIN (implicit full access) and DEALER/VENDOR (no Admin Console access).';
