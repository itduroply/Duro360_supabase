-- App Launcher finishes its daily reload by about 12:00 IST and gives the
-- sales lines new ids. reconcile_sales() ran at 21:00 UTC (02:30 IST), so the
-- portal showed old and new lines together for most of the day.
-- Now it runs at 07:15 UTC (12:45 IST): after the reload, and after
-- sync_sales() (every 15 minutes) has picked up the new rows.
-- pg_cron uses UTC. If the reload time changes, change this one line.

select cron.unschedule('reconcile-sales');
select cron.schedule('reconcile-sales', '15 7 * * *', $$select public.reconcile_sales()$$);
