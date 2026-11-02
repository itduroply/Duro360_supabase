-- complaint_dealers() also returns the dealer's market, city, state, customer
-- group and salesman, so the complaint form can show them once a dealer is picked.
-- Market comes from dealer_directory. City, state, group and salesman come from the
-- dealer's sales rows in this branch. Credit limit is left out on purpose.
--
-- Needs 20261124120000_complaint_register_details.sql applied first.

drop function if exists public.complaint_dealers(text);
create function public.complaint_dealers(p_branch text)
returns table (
  customer_code text, customer_name text, zone text, selling_branch text,
  mobile_no text, email text,
  market_name text, city text, state text, customer_group text, salesman text
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.can_manage_complaints() then
    raise exception 'You do not have access to complaints.';
  end if;
  if p_branch not in (select a.branch_name from public.complaint_allowed_branches() a) then
    raise exception 'You can only file complaints for your own selling branches.';
  end if;

  return query
  select s.customer_code,
         coalesce(max(s.customer_name), max(d.customer_name), s.customer_code),
         max(s.zone),
         p_branch,
         nullif(trim(max(d.mobile_no)), ''),
         nullif(trim(max(d.email)), ''),
         nullif(trim(coalesce(max(d.market_name), max(s.market_name))), ''),
         nullif(trim(max(s.city)), ''),
         nullif(trim(max(s.state)), ''),
         nullif(trim(max(s.customer_group)), ''),
         nullif(trim(max(s.agent_salesman_name)), '')
  from public.dealer_sales s
  left join public.dealer_directory d on d.customer_code = s.customer_code
  where s.selling_branch = p_branch and s.customer_code is not null
  group by s.customer_code
  order by 2;
end;
$$;

revoke all on function public.complaint_dealers(text) from public;
grant execute on function public.complaint_dealers(text) to authenticated;
