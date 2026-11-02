-- Add the dealer's cluster (dealer_sales.cluster_name) to the two dealer RPCs the
-- complaint form uses, so the dealer card can show it under the dealer name.
-- The return type changes, so the functions are dropped and created again.

drop function if exists public.complaint_dealers(text);
drop function if exists public.complaint_dealer_details(uuid);

create function public.complaint_dealers(p_branch text)
returns table(customer_code text, customer_name text, zone text, selling_branch text, mobile_no text, email text, market_name text, city text, state text, customer_group text, salesman text, cluster_name text)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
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
         nullif(trim(max(s.agent_salesman_name)), ''),
         nullif(trim(max(s.cluster_name)), '')
  from public.dealer_sales s
  left join public.dealer_directory d on d.customer_code = s.customer_code
  where s.selling_branch = p_branch and s.customer_code is not null
  group by s.customer_code
  order by 2;
end;
$function$;

create function public.complaint_dealer_details(p_complaint uuid)
returns table(customer_code text, customer_name text, zone text, selling_branch text, mobile_no text, email text, market_name text, city text, state text, customer_group text, salesman text, cluster_name text)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare
  c public.complaints%rowtype;
begin
  select * into c from public.complaints where id = p_complaint;
  if not found
     or not public.can_see_complaint(c.id, c.filed_by, c.current_approver_id, c.status) then
    raise exception 'You do not have access to this complaint.';
  end if;

  return query
  select c.dealer_code,
         coalesce(max(s.customer_name), max(d.customer_name), c.dealer_name, c.dealer_code),
         max(s.zone),
         c.selling_branch,
         nullif(trim(max(d.mobile_no)), ''),
         nullif(trim(max(d.email)), ''),
         nullif(trim(coalesce(max(d.market_name), max(s.market_name))), ''),
         nullif(trim(max(s.city)), ''),
         nullif(trim(max(s.state)), ''),
         nullif(trim(max(s.customer_group)), ''),
         nullif(trim(max(s.agent_salesman_name)), ''),
         nullif(trim(max(s.cluster_name)), '')
  from (select 1) one
  left join public.dealer_sales s on s.customer_code = c.dealer_code
  left join public.dealer_directory d on d.customer_code = c.dealer_code;
end;
$function$;

revoke all on function public.complaint_dealers(text) from public;
revoke all on function public.complaint_dealer_details(uuid) from public;
grant execute on function public.complaint_dealers(text) to authenticated;
grant execute on function public.complaint_dealer_details(uuid) to authenticated;
