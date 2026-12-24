-- Dealer Unlocking: a Godown role. Godown sees the same list and detail as EDP,
-- read-only: it cannot close a request (credit-close-requisition stays EDP only).
-- Add a person as Godown from Dealer Unlocking > Credit Users > Godown.

begin;

insert into public.mst_role (role_id, role_name, is_active)
values ((select coalesce(max(role_id), 0) + 1 from public.mst_role), 'Godown', true)
on conflict (role_name) do update set is_active = true, updated_at = now();

commit;

select role_id, role_name, is_active from public.mst_role order by role_id;
