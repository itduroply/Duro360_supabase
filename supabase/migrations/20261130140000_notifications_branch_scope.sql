-- Notifications: send by branch, to employees and to dealers.
--
--   scope ALL       -> every employee, or every dealer
--   scope BRANCH    -> only the branches listed in `branches`
--                      Dealers: dealer_directory.selling_branch (for example NCR, WEST U.P.)
--                      Employees: profiles.hr_branch (the HR branch, for example DELHI BRANCH OFFICE).
--                      The two lists are different, as the HR sync note in
--                      20261128160000_hr_users_sync.sql explains.
--   scope SELECTED  -> only the dealers listed in `dealer_codes` (dealers only)
--
-- Needs 20261130130000_add_notifications.sql applied first.

drop policy if exists "notifications_select" on public.notifications;

alter table public.notifications add column if not exists scope text;
alter table public.notifications add column if not exists branches text[] not null default '{}';

update public.notifications set scope = coalesce(dealer_scope, 'ALL') where scope is null;

-- Dropping the column also drops the old checks that used it.
alter table public.notifications drop column dealer_scope;

alter table public.notifications alter column scope set not null;
alter table public.notifications
  add constraint notifications_scope_check check (scope in ('ALL', 'SELECTED', 'BRANCH')),
  add constraint notifications_scope_audience_check check (audience = 'DEALERS' or scope <> 'SELECTED'),
  add constraint notifications_selected_check check (scope <> 'SELECTED' or cardinality(dealer_codes) > 0),
  add constraint notifications_branch_check check (scope <> 'BRANCH' or cardinality(branches) > 0);

-- The signed-in person's own branch. Security definer, because
-- dealer_directory has no policy for the browser.
create or replace function public.current_dealer_branch()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select d.selling_branch
  from public.profiles p
  join public.dealer_directory d on d.customer_code = p.dealer_code
  where p.id = auth.uid() and p.role = 'DEALER' and p.status = 'ACTIVE'
$$;

create or replace function public.current_employee_branch()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select hr_branch
  from public.profiles
  where id = auth.uid() and role in ('ADMIN', 'SUPERADMIN') and status = 'ACTIVE'
$$;

revoke all on function public.current_dealer_branch() from public;
revoke all on function public.current_employee_branch() from public;
grant execute on function public.current_dealer_branch() to authenticated;
grant execute on function public.current_employee_branch() to authenticated;

create policy "notifications_select"
  on public.notifications for select
  to authenticated
  using (
    public.can_manage_notifications()
    or (
      (status = 'Sent' or (status = 'Scheduled' and scheduled_at <= now()))
      and (
        (audience = 'EMPLOYEES'
          and exists (select 1 from public.profiles p
                      where p.id = auth.uid() and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN'))
          and (scope = 'ALL' or public.current_employee_branch() = any (branches)))
        or (audience = 'DEALERS'
          and public.current_dealer_code() is not null
          and (
            scope = 'ALL'
            or (scope = 'SELECTED' and public.current_dealer_code() = any (dealer_codes))
            or (scope = 'BRANCH' and public.current_dealer_branch() = any (branches))
          ))
      )
    )
  );

-- The sender's dealer list now carries the branch.
drop function if exists public.notification_dealers();
create function public.notification_dealers()
returns table (dealer_code text, dealer_name text, selling_branch text)
language sql
stable
security definer
set search_path = public
as $$
  select p.dealer_code, p.name, d.selling_branch
  from public.profiles p
  left join public.dealer_directory d on d.customer_code = p.dealer_code
  where public.can_manage_notifications()
    and p.role = 'DEALER'
    and p.status = 'ACTIVE'
    and p.dealer_code is not null
  order by p.name
$$;

revoke all on function public.notification_dealers() from public;
grant execute on function public.notification_dealers() to authenticated;

-- Employee branches with the number of active logins in each.
create function public.notification_employee_branches()
returns table (branch text, people integer)
language sql
stable
security definer
set search_path = public
as $$
  select hr_branch, count(*)::integer
  from public.profiles
  where public.can_manage_notifications()
    and role = 'ADMIN'
    and status = 'ACTIVE'
    and hr_branch is not null
  group by hr_branch
  order by hr_branch
$$;

revoke all on function public.notification_employee_branches() from public;
grant execute on function public.notification_employee_branches() to authenticated;
