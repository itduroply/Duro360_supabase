

alter table public.dealer_directory add column if not exists credit_days integer;

create or replace function public.dealer_directory_set_credit_days()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.credit_days := (select t.days from public.payment_terms t where t.term_code = new.term_code);
  return new;
end;
$$;

drop trigger if exists dealer_directory_credit_days on public.dealer_directory;
create trigger dealer_directory_credit_days
  before insert or update on public.dealer_directory
  for each row execute function public.dealer_directory_set_credit_days();

-- Fill existing rows now.
update public.dealer_directory d
set credit_days = t.days
from public.payment_terms t
where t.term_code = d.term_code;

-- Check: CV0117 should show 7.
select customer_code, customer_name, term_code, credit_days
from public.dealer_directory
where customer_code = 'CV0117';
