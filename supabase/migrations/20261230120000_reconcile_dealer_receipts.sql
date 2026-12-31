-- dealer_receipts must match App Launcher's "DUROPLY".receipts line for line.
-- App Launcher reloads receipts every day and gives each line a new id.
-- sync_receipts() only adds and updates rows by id, so every reload added a
-- full new copy and the old copies stayed. On 30 Dec 2026 dealer_receipts
-- held 75,126 rows of which only 13,721 were unique; Ventura (CV0047) showed
-- 30 copies of each December line.
--
-- reconcile_receipts() reads every receipts.id from Launcher (id only) and
-- deletes the rows here whose id no longer exists there. Same design as
-- reconcile_sales(). Run once by hand, then it runs every day:
--   select public.reconcile_receipts();
--   select * from public.sync_log where job = 'receipts_reconcile' order by id desc limit 5;
--
-- App Launcher is READ-ONLY for this portal: GET only.
-- Safe by design: nothing is deleted unless the whole id list was read, and
-- rows with an id above the last one read are kept (they may be new rows that
-- sync_receipts() added while this ran).
-- rows_received in sync_log = rows deleted here.

create or replace function public.reconcile_receipts(max_pages integer default 300)
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  page_size constant integer := 1000;
  base_url text;
  api_key text;
  log_id bigint;
  last_id bigint := 0;
  max_id bigint;
  ids bigint[] := '{}';
  resp extensions.http_response;
  batch jsonb;
  n integer;
  finished boolean := false;
  deleted integer;
begin
  -- Same lock as sync_receipts(): the two never run together.
  if not pg_try_advisory_xact_lock(hashtext('public.sync_receipts')) then
    return 0;
  end if;

  insert into sync_log (job) values ('receipts_reconcile') returning id into log_id;

  begin
    select decrypted_secret into base_url from vault.decrypted_secrets where name = 'app_launcher_url';
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'app_launcher_service_key';
    if base_url is null or api_key is null then
      raise exception 'Vault secrets app_launcher_url / app_launcher_service_key are not set';
    end if;

    perform http_set_curlopt('CURLOPT_TIMEOUT_MS', '30000');

    for page in 1..max_pages loop
      -- GET only: this function must never write to App Launcher.
      select * into resp from http((
        'GET',
        base_url || '/rest/v1/receipts?select=id&id=gt.' || last_id || '&order=id.asc&limit=' || page_size,
        array[
          http_header('apikey', api_key),
          http_header('Authorization', 'Bearer ' || api_key),
          http_header('Accept-Profile', 'DUROPLY')
        ],
        null,
        null
      )::http_request);

      if resp.status <> 200 then
        raise exception 'App Launcher HTTP %: %', resp.status, left(resp.content, 500);
      end if;

      batch := resp.content::jsonb;
      n := jsonb_array_length(batch);

      if n > 0 then
        ids := ids || array(select (e ->> 'id')::bigint from jsonb_array_elements(batch) e);
        last_id := (batch -> (n - 1) ->> 'id')::bigint;
      end if;

      if n < page_size then
        finished := true;
        exit;
      end if;
    end loop;

    -- An incomplete or empty list must never delete anything.
    if not finished then
      raise exception 'Id list not complete after % pages; nothing deleted', max_pages;
    end if;
    if cardinality(ids) = 0 then
      raise exception 'App Launcher returned no ids; nothing deleted';
    end if;

    max_id := last_id;

    delete from dealer_receipts
    where src_id <= max_id
      and src_id not in (select unnest(ids));  -- hashed lookup, fast for ~75k rows
    get diagnostics deleted = row_count;

    update sync_log set status = 'OK', finished_at = now(), rows_received = deleted where id = log_id;
    return deleted;
  exception when others then
    update sync_log set status = 'FAILED', finished_at = now(), rows_received = 0, error = sqlerrm where id = log_id;
    return -1;
  end;
end;
$$;

-- security definer reads Vault: only the database owner (pg_cron) may run it.
revoke all on function public.reconcile_receipts(integer) from public, anon, authenticated;

-- App Launcher reloads receipts once a day, at a time that varies. Run 4
-- minutes after every sync_receipts() run (11,26,41,56), so old copies are
-- gone within 15 minutes of a reload. One run is about 14 id-only GETs.
-- pg_cron uses UTC.
select cron.schedule('reconcile-receipts', '0,15,30,45 * * * *', $$select public.reconcile_receipts()$$);
