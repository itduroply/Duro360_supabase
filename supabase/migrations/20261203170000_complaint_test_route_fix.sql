-- Fix for 20261203160000_complaint_test_route.sql: the database refuses a DELETE with no
-- WHERE ("DELETE requires a WHERE clause"), so Save and Clear failed. Same two functions,
-- now with "where true".

create or replace function public.complaint_test_route_save(p jsonb)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  k text;
  v text;
begin
  if not public.complaint_test_is_superadmin() then raise exception 'Only the Super Admin can change this.'; end if;
  if nullif(p ->> 'FILER', '') is null then raise exception 'Choose the test filer.'; end if;
  delete from public.complaint_test_route where true;
  for k, v in select key, value from jsonb_each_text(p) loop
    if k in ('FILER', 'L1', 'L2', 'L3', 'L4', 'FACTORY', 'ACCOUNTS') and nullif(v, '') is not null then
      insert into public.complaint_test_route (role, profile_id)
      select k, pr.id from public.profiles pr where pr.id = v::uuid and pr.status = 'ACTIVE';
      if not found then raise exception 'The person chosen for % is not an active user.', k; end if;
    end if;
  end loop;
end;
$$;
revoke all on function public.complaint_test_route_save(jsonb) from public, anon;
grant execute on function public.complaint_test_route_save(jsonb) to authenticated;

create or replace function public.complaint_test_route_clear()
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.complaint_test_is_superadmin() then raise exception 'Only the Super Admin can change this.'; end if;
  delete from public.complaint_test_route where true;
end;
$$;
revoke all on function public.complaint_test_route_clear() from public, anon;
grant execute on function public.complaint_test_route_clear() to authenticated;

notify pgrst, 'reload schema';
