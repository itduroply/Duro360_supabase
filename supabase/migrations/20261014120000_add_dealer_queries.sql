-- Dealer queries and complaints.
--
--   Dealer raises a query on the Dealer Portal (src/pages/DealerPortal/DealerQueries.jsx)
--   -> row is Open, with a ticket number (Q-00001)
--   -> Duro team sees it on the Console (src/pages/Queries/QueriesPage.jsx),
--      replies (status becomes In Progress) and marks it Resolved
--   -> the Dealer sees every reply and the status on the Dealer Portal.
--      A Dealer reply on a Resolved query opens it again.
--
-- Browsers only read these tables. Every write goes through the functions
-- below, which do their own checks (who may reply, which status may follow).

create sequence public.query_ticket_seq;

create table public.dealer_queries (
  id uuid primary key default gen_random_uuid(),
  ticket_no text not null unique,
  dealer_code text not null references public.dealer_directory (customer_code),
  -- Copied at raise time, so the ticket keeps the name it was raised under.
  dealer_name text not null,
  type text not null check (type in ('Query', 'Complaint')),
  related text not null check (related in ('Order', 'Invoice', 'Payment', 'Scheme', 'Other')),
  reference text,
  subject text not null check (length(trim(subject)) > 0),
  status text not null default 'Open' check (status in ('Open', 'In Progress', 'Resolved', 'Closed')),
  resolved_at timestamptz,
  resolved_by uuid references public.profiles (id) on delete set null,
  created_by uuid references public.profiles (id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index idx_dealer_queries_dealer on public.dealer_queries (dealer_code, created_at desc);
create index idx_dealer_queries_status on public.dealer_queries (status, created_at desc);

create trigger dealer_queries_set_updated_at
  before update on public.dealer_queries
  for each row execute function public.set_updated_at();

create table public.dealer_query_messages (
  id uuid primary key default gen_random_uuid(),
  query_id uuid not null references public.dealer_queries (id) on delete cascade,
  -- DEALER wrote it, or DUROPLY (the Duro team).
  sender text not null check (sender in ('DEALER', 'DUROPLY')),
  sender_name text not null,
  body text not null check (length(trim(body)) > 0),
  created_by uuid references public.profiles (id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);

create index idx_dealer_query_messages_query on public.dealer_query_messages (query_id, created_at);

-- True for a SUPERADMIN, or an ADMIN (Employees included) granted the
-- `queries` feature. Same shape as can_manage_warranty().
create function public.can_manage_queries()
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
      and (role = 'SUPERADMIN' or (role = 'ADMIN' and permissions ? 'queries'))
  )
$$;

revoke all on function public.can_manage_queries() from public;
grant execute on function public.can_manage_queries() to authenticated;

alter table public.dealer_queries enable row level security;
alter table public.dealer_query_messages enable row level security;

create policy "dealer_queries_select"
  on public.dealer_queries for select
  to authenticated
  using (public.can_manage_queries() or dealer_code = public.current_dealer_code());

create policy "dealer_query_messages_select"
  on public.dealer_query_messages for select
  to authenticated
  using (
    exists (
      select 1 from public.dealer_queries q
      where q.id = query_id
        and (public.can_manage_queries() or q.dealer_code = public.current_dealer_code())
    )
  );

-- Dealer raises a query or complaint, with the first message.
create function public.raise_dealer_query(p_type text, p_related text, p_reference text, p_subject text, p_message text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  code text := public.current_dealer_code();
  dname text;
  new_id uuid := gen_random_uuid();
begin
  if code is null then
    raise exception 'Only a signed-in Dealer can raise a query.';
  end if;
  if p_type not in ('Query', 'Complaint') then
    raise exception 'Choose Query or Complaint.';
  end if;
  if p_related not in ('Order', 'Invoice', 'Payment', 'Scheme', 'Other') then
    raise exception 'Choose what the query is related to.';
  end if;
  if length(trim(coalesce(p_subject, ''))) = 0 then
    raise exception 'Enter a subject.';
  end if;
  if length(trim(coalesce(p_message, ''))) = 0 then
    raise exception 'Enter a message.';
  end if;

  dname := coalesce((select customer_name from public.dealer_directory where customer_code = code), code);

  insert into public.dealer_queries (id, ticket_no, dealer_code, dealer_name, type, related, reference, subject)
  values (
    new_id,
    'Q-' || lpad(nextval('public.query_ticket_seq')::text, 5, '0'),
    code, dname, p_type, p_related,
    nullif(trim(coalesce(p_reference, '')), ''),
    trim(p_subject)
  );

  insert into public.dealer_query_messages (query_id, sender, sender_name, body)
  values (new_id, 'DEALER', dname, trim(p_message));

  return new_id;
end;
$$;

revoke all on function public.raise_dealer_query(text, text, text, text, text) from public;
grant execute on function public.raise_dealer_query(text, text, text, text, text) to authenticated;

-- A reply, from the Dealer on its own query or from the Duro team on any.
-- Duro team reply: Open becomes In Progress. Dealer reply: Resolved opens again.
create function public.reply_dealer_query(p_query_id uuid, p_body text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  q public.dealer_queries;
  code text := public.current_dealer_code();
  staff boolean := public.can_manage_queries();
begin
  if length(trim(coalesce(p_body, ''))) = 0 then
    raise exception 'Write a message first.';
  end if;

  select * into q from public.dealer_queries where id = p_query_id for update;
  if q.id is null then
    raise exception 'Query not found.';
  end if;
  if q.status = 'Closed' then
    raise exception 'This query is closed.';
  end if;

  if staff then
    insert into public.dealer_query_messages (query_id, sender, sender_name, body)
    values (
      p_query_id, 'DUROPLY',
      coalesce((select name from public.profiles where id = auth.uid()), 'Duroply Support'),
      trim(p_body)
    );
    if q.status = 'Open' then
      update public.dealer_queries set status = 'In Progress' where id = p_query_id;
    end if;
  elsif code is not null and code = q.dealer_code then
    insert into public.dealer_query_messages (query_id, sender, sender_name, body)
    values (p_query_id, 'DEALER', q.dealer_name, trim(p_body));
    if q.status = 'Resolved' then
      update public.dealer_queries set status = 'Open', resolved_at = null, resolved_by = null where id = p_query_id;
    end if;
  else
    raise exception 'You do not have access to this query.';
  end if;
end;
$$;

revoke all on function public.reply_dealer_query(uuid, text) from public;
grant execute on function public.reply_dealer_query(uuid, text) to authenticated;

-- Duro team sets the status: In Progress, Resolved or Closed (or Open again).
create function public.set_dealer_query_status(p_query_id uuid, p_status text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.can_manage_queries() then
    raise exception 'You do not have access to update queries.';
  end if;
  if p_status not in ('Open', 'In Progress', 'Resolved', 'Closed') then
    raise exception 'Unknown status.';
  end if;

  update public.dealer_queries
  set status = p_status,
      resolved_at = case when p_status = 'Resolved' then now() when p_status = 'Closed' then coalesce(resolved_at, now()) else null end,
      resolved_by = case when p_status in ('Resolved', 'Closed') then coalesce(auth.uid(), resolved_by) else null end
  where id = p_query_id;

  if not found then
    raise exception 'Query not found.';
  end if;
end;
$$;

revoke all on function public.set_dealer_query_status(uuid, text) from public;
grant execute on function public.set_dealer_query_status(uuid, text) to authenticated;
