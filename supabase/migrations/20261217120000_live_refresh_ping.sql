-- Live refresh: tell open pages that a module's data changed, so lists update
-- without a page refresh.
--
-- After any insert, update or delete on a module table, one Realtime broadcast
-- is sent on the channel `live:<topic>` with event `changed`. The payload is
-- empty: it carries no record data. The page then loads its list again through
-- its own RPC or edge function, so each person still sees only what their
-- access allows. Frontend side: src/lib/liveRefresh.js.
--
-- The trigger runs once per statement, not once per row, so a bulk change
-- sends one message.

create or replace function public.live_ping()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  begin
    perform realtime.send('{}'::jsonb, 'changed', 'live:' || tg_argv[0], false);
  exception when others then
    -- A missed message must never stop the save. The page polls every 60 seconds as a backup.
    raise warning 'live_ping(%) failed: %', tg_argv[0], sqlerrm;
  end;
  return null;
end;
$$;

revoke all on function public.live_ping() from public, anon, authenticated;

do $$
declare
  t record;
begin
  for t in
    select * from (values
      -- Dealer Unlocking (credit approval)
      ('requisition',                'credit'),
      ('requisition_approval',       'credit'),
      ('requisition_first_approval', 'credit'),
      ('requisition_closure',        'credit'),
      ('requisition_query',          'credit'),
      ('requisition_rejection',      'credit'),
      -- Customer Requisition
      ('cvr_applications',           'cvr'),
      -- IT Peripherals
      ('it_requisitions',            'itr'),
      -- Complaints
      ('complaints',                 'complaints'),
      ('complaint_approval',         'complaints'),
      -- Expense
      ('expense_claim',              'expense'),
      ('expense_step',               'expense'),
      ('expense_advance',            'expense'),
      ('expense_travel',             'expense'),
      -- Dealer Queries
      ('dealer_queries',             'queries'),
      ('dealer_query_messages',      'queries'),
      -- Visiting Card
      ('visiting_card_requisitions', 'vc')
    ) as v(tbl, topic)
  loop
    execute format('drop trigger if exists live_ping on public.%I', t.tbl);
    execute format(
      'create trigger live_ping after insert or update or delete on public.%I '
      'for each statement execute function public.live_ping(%L)',
      t.tbl, t.topic
    );
  end loop;
end $$;
