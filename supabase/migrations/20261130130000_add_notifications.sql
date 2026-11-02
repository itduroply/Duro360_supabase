-- Notifications sent from the Console (src/pages/Notifications/NotificationsPage.jsx).
--
--   audience = EMPLOYEES -> shown on the Duro 360 employee portal, to every Employee/Admin
--   audience = DEALERS   -> shown on the Dealer Portal, to all dealers (dealer_scope ALL)
--                           or only to the dealers listed in dealer_codes (SELECTED)
--
-- A row is visible to its readers once it is Sent, or Scheduled with a
-- scheduled_at that has passed. The people who send (Super Admin, or an Admin
-- granted `notifications`) write the rows directly; RLS does the checks.

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(trim(title)) > 0),
  message text not null check (length(trim(message)) > 0),
  audience text not null check (audience in ('EMPLOYEES', 'DEALERS')),
  dealer_scope text check (dealer_scope in ('ALL', 'SELECTED')),
  dealer_codes text[] not null default '{}',
  status text not null default 'Sent' check (status in ('Sent', 'Scheduled', 'Draft')),
  scheduled_at timestamptz,
  sent_at timestamptz,
  created_by uuid references public.profiles (id) on delete set null default auth.uid(),
  created_by_name text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((audience = 'DEALERS') = (dealer_scope is not null)),
  check (dealer_scope is distinct from 'SELECTED' or cardinality(dealer_codes) > 0),
  check (status <> 'Scheduled' or scheduled_at is not null)
);

create index idx_notifications_audience on public.notifications (audience, status, created_at desc);

create trigger notifications_set_updated_at
  before update on public.notifications
  for each row execute function public.set_updated_at();

create function public.can_manage_notifications()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.profiles
    where id = auth.uid()
      and status = 'ACTIVE'
      and (role = 'SUPERADMIN' or (role = 'ADMIN' and permissions ? 'notifications'))
  )
$$;

revoke all on function public.can_manage_notifications() from public;
grant execute on function public.can_manage_notifications() to authenticated;

alter table public.notifications enable row level security;

-- Senders see everything. Employees and dealers see what was sent to them.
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
                      where p.id = auth.uid() and p.status = 'ACTIVE' and p.role in ('ADMIN', 'SUPERADMIN')))
        or (audience = 'DEALERS'
          and (dealer_scope = 'ALL' or public.current_dealer_code() = any (dealer_codes))
          and public.current_dealer_code() is not null)
      )
    )
  );

create policy "notifications_insert"
  on public.notifications for insert
  to authenticated
  with check (public.can_manage_notifications());

create policy "notifications_update"
  on public.notifications for update
  to authenticated
  using (public.can_manage_notifications())
  with check (public.can_manage_notifications());

create policy "notifications_delete"
  on public.notifications for delete
  to authenticated
  using (public.can_manage_notifications());

-- Dealers who have a portal login: the list the sender picks from, and the
-- people who will actually see a notification.
create function public.notification_dealers()
returns table (dealer_code text, dealer_name text)
language sql
stable
security definer
set search_path = public
as $$
  select p.dealer_code, p.name
  from public.profiles p
  where public.can_manage_notifications()
    and p.role = 'DEALER'
    and p.status = 'ACTIVE'
    and p.dealer_code is not null
  order by p.name
$$;

revoke all on function public.notification_dealers() from public;
grant execute on function public.notification_dealers() to authenticated;

-- Active employee logins, for the recipient count shown before sending.
create function public.notification_employee_count()
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select case when public.can_manage_notifications()
    then (select count(*)::integer from public.profiles where role = 'ADMIN' and status = 'ACTIVE')
    else 0 end
$$;

revoke all on function public.notification_employee_count() from public;
grant execute on function public.notification_employee_count() to authenticated;

-- Remove old test notifications, if any.
delete from public.notifications;
