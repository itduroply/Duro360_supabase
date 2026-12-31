-- Dealer Unlocking: one person can hold more than one credit role.
--
-- employee_profile.role_id stays the main role (what the Credit Users screen
-- shows and edits). extra_role_ids adds more roles on top. For now it is set
-- by hand in SQL; there is no screen for it yet.
--
-- Used so far for EDP and Godown: the EDP list, the EDP conversation and
-- "Close request" accept a person whose main OR extra role is EDP (or Godown
-- for the read-only screens). The page shows a role switch when a person has
-- more than one role.
--
-- Give a Requester EDP access as well (3 = EDP in mst_role):
--   update public.employee_profile
--   set extra_role_ids = array(select distinct unnest(extra_role_ids || array[3::bigint]))
--   where employee_code = '<code>';
-- Take it away again:
--   update public.employee_profile
--   set extra_role_ids = array_remove(extra_role_ids, 3::bigint)
--   where employee_code = '<code>';

alter table public.employee_profile
  add column if not exists extra_role_ids bigint[] not null default '{}';
