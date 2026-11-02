-- dealer_sales must match App Launcher's "DUROPLY".sales line for line.
-- sync_sales() only adds and updates rows. When Launcher deletes a line or
-- gives a document new line ids, the old rows stayed here, so line counts and
-- amounts were too high (documents matched, lines did not).
--
-- reconcile_sales() reads every sales.id from Launcher (id only) and deletes
-- the rows here whose id no longer exists there. Run once by hand, then it
-- runs every night:
--   select public.reconcile_sales();
--   select * from public.sync_log order by id desc limit 5;
--
-- App Launcher is READ-ONLY for this portal: GET only.
-- Safe by design: nothing is deleted unless the whole id list was read, and
-- rows with an id above the last one read are kept (they may be new rows that
-- sync_sales() added while this ran).
-- rows_received in sync_log = rows deleted here.

create function public.reconcile_sales(max_pages integer default 300)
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
  -- Same lock as sync_sales(): the two never run together.
  if not pg_try_advisory_xact_lock(hashtext('public.sync_sales')) then
    return 0;
  end if;

  insert into sync_log (job) values ('sales_reconcile') returning id into log_id;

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
        base_url || '/rest/v1/sales?select=id&id=gt.' || last_id || '&order=id.asc&limit=' || page_size,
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

    delete from dealer_sales
    where src_id <= max_id
      and src_id <> all (ids);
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
revoke all on function public.reconcile_sales(integer) from public, anon, authenticated;

-- Every night, after the sales history sync (20:40 UTC).
select cron.schedule('reconcile-sales', '0 21 * * *', $$select public.reconcile_sales()$$);
