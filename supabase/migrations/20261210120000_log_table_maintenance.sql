-- Keep the pg_cron / pg_net log tables small, cut the per-minute churn, and
-- expose a health check that can raise an alarm when maintenance stops.
--
-- Why (incident 2026-12): the 500 MB Free-plan database reached ~908 MB.
-- 709 MB was cron.job_run_details (one insert + status updates per job run,
-- never purged by pg_cron) and 187 MB was net._http_response holding ~155 live
-- rows. Both tables are written by background workers (the pg_cron launcher and
-- the pg_net worker), and those writes do not show up in pg_stat_all_tables:
-- right after the cleanup, 12 rows had been inserted into each table while
-- n_tup_ins did not move. Autovacuum decides from those statistics, so it
-- effectively never vacuumed these two tables (last autovacuum of
-- net._http_response: 2026-08-05). The dead space then made pg_net's own
-- per-loop TTL delete scan an ever-growing heap, which used up the Disk IO
-- budget and caused ~30k "job startup timeout" cron failures.
--
-- So these two tables are maintained explicitly here instead of relying on
-- autovacuum. We cannot change their storage parameters (they are owned by
-- supabase_admin) and pg_net.ttl / cron.log_run need superuser, but the
-- `postgres` role can DELETE from both and has MAINTAIN on both.
--
-- Forward-only and idempotent: every unschedule is guarded by jobname.

-- (1) Remove leftovers of the earlier attempts ------------------------------
select cron.unschedule(jobid)
  from cron.job
  where jobname in ('prune-cron-run-history', 'prune-cron-history-daily');

drop schema if exists adhan_maintenance cascade;

-- (2) Hourly prune: bounded deletes on small tables --------------------------
-- 2 days of cron history is enough to debug; nothing reads pg_net responses
-- (the cron calls are fire-and-forget), so 1 hour is plenty there.
select cron.unschedule(jobid) from cron.job where jobname = 'prune-log-tables';

select cron.schedule(
  'prune-log-tables',
  '7 * * * *',
  $$
  delete from cron.job_run_details where end_time < now() - interval '2 days';
  delete from net._http_response    where created  < now() - interval '1 hour';
  $$
);

-- (3) Hourly vacuum: autovacuum cannot see these tables (see header) --------
-- Must stay a single statement: VACUUM cannot run inside a transaction block.
select cron.unschedule(jobid) from cron.job where jobname = 'vacuum-log-tables';

select cron.schedule(
  'vacuum-log-tables',
  '12 * * * *',
  $$vacuum (analyze) cron.job_run_details, net._http_response$$
);

-- (4) Only call the Edge Functions when there is work -----------------------
-- push-prayer only acts on devices silent for >= 3 h (SHORT_STALE_MS in
-- supabase/functions/_shared/device-gating.ts) that are not rate limited.
-- Checking that in SQL first skips the HTTP call, the Edge Function invocation
-- and the pg_net response row on minutes with nothing to send.
-- KEEP '3 hours' IN SYNC WITH SHORT_STALE_MS.
select cron.unschedule(jobid) from cron.job where jobname = 'push-prayer-every-minute';

select cron.schedule(
  'push-prayer-every-minute',
  '* * * * *',
  $$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name = 'supabase_url')
           || '/functions/v1/push-prayer',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret')
    ),
    body := jsonb_build_object('source', 'cron')
  )
  where exists (
    select 1 from public.devices
    where last_seen_at < now() - interval '3 hours'
      and (rate_limited_until is null or rate_limited_until < now())
  );
  $$
);

-- push-receipts only does work for push_log rows from the last 24 h that still
-- carry an Expo ticket id (RECEIPT_LOOKBACK_HOURS in push-receipts/index.ts).
select cron.unschedule(jobid) from cron.job where jobname = 'push-receipts-every-five-minutes';

select cron.schedule(
  'push-receipts-every-five-minutes',
  '*/5 * * * *',
  $$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name = 'supabase_url')
           || '/functions/v1/push-receipts',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret')
    ),
    body := jsonb_build_object('source', 'cron')
  )
  where exists (
    select 1 from public.push_log
    where sent_at >= now() - interval '24 hours'
      and expo_response ? 'id'
  );
  $$
);

-- (5) Health check ----------------------------------------------------------
-- `select public.db_health();` returns {"ok": bool, "problems": [...], ...}.
create or replace function public.db_health()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_expected text[] := array[
    'push-prayer-every-minute',
    'push-receipts-every-five-minutes',
    'cleanup-stale-data',
    'prune-log-tables',
    'vacuum-log-tables',
    'health-heartbeat'
  ];
  v_maintenance text[] := array['cleanup-stale-data', 'prune-log-tables', 'vacuum-log-tables'];
  v_db_mb     numeric := pg_database_size(current_database()) / 1048576.0;
  v_cron_mb   numeric := pg_total_relation_size('cron.job_run_details') / 1048576.0;
  v_resp_mb   numeric := pg_total_relation_size('net._http_response') / 1048576.0;
  v_queue     bigint  := (select count(*) from net.http_request_queue);
  v_missing   text[];
  v_inactive  text[];
  v_failed    jsonb;
  v_last_vac  timestamptz;
  v_oldest    timestamptz;
  v_problems  text[] := '{}';
begin
  select coalesce(array_agg(n), '{}') into v_missing
    from unnest(v_expected) as n
    where not exists (select 1 from cron.job j where j.jobname = n);

  select coalesce(array_agg(j.jobname), '{}') into v_inactive
    from cron.job j
    where j.jobname = any (v_expected) and not j.active;

  select coalesce(jsonb_object_agg(s.jobname, s.cnt), '{}') into v_failed
    from (
      select j.jobname, count(*) as cnt
      from cron.job_run_details d
      join cron.job j on j.jobid = d.jobid
      where d.status = 'failed' and d.start_time > now() - interval '6 hours'
      group by j.jobname
    ) s;

  select max(d.end_time) into v_last_vac
    from cron.job_run_details d
    join cron.job j on j.jobid = d.jobid
    where j.jobname = 'vacuum-log-tables' and d.status = 'succeeded';

  select min(start_time) into v_oldest from cron.job_run_details;

  if v_db_mb > 300 then
    v_problems := v_problems || format('database is %s MB (Free plan limit 500 MB)', round(v_db_mb));
  end if;
  if v_cron_mb > 25 then
    v_problems := v_problems || format('cron.job_run_details is %s MB', round(v_cron_mb));
  end if;
  if v_resp_mb > 25 then
    v_problems := v_problems || format('net._http_response is %s MB', round(v_resp_mb));
  end if;
  if v_queue > 500 then
    v_problems := v_problems || format('%s pg_net requests queued', v_queue);
  end if;
  if cardinality(v_missing) > 0 then
    v_problems := v_problems || format('cron jobs missing: %s', array_to_string(v_missing, ', '));
  end if;
  if cardinality(v_inactive) > 0 then
    v_problems := v_problems || format('cron jobs inactive: %s', array_to_string(v_inactive, ', '));
  end if;
  if exists (select 1 from jsonb_object_keys(v_failed) k where k = any (v_maintenance)) then
    v_problems := v_problems || format('maintenance job failed in the last 6 h: %s', v_failed);
  end if;
  if coalesce((v_failed ->> 'push-prayer-every-minute')::int, 0) > 30 then
    v_problems := v_problems || format('push-prayer failed %s times in the last 6 h',
                                       v_failed ->> 'push-prayer-every-minute');
  end if;
  -- Only judge the vacuum once there is more than 3 h of history to look at.
  if v_oldest < now() - interval '3 hours'
     and (v_last_vac is null or v_last_vac < now() - interval '3 hours') then
    v_problems := v_problems || format('vacuum-log-tables last succeeded at %s', coalesce(v_last_vac::text, 'never'));
  end if;

  return jsonb_build_object(
    'ok', cardinality(v_problems) = 0,
    'problems', to_jsonb(v_problems),
    'checked_at', now(),
    'db_mb', round(v_db_mb, 1),
    'job_run_details_mb', round(v_cron_mb, 1),
    'http_response_mb', round(v_resp_mb, 1),
    'http_queue', v_queue,
    'failed_runs_6h', v_failed
  );
end;
$$;

revoke all on function public.db_health() from public, anon, authenticated;
grant execute on function public.db_health() to service_role;

-- (6) Heartbeat to an external monitor (dead man's switch) ------------------
-- Every hour, POST the health report to the URL in the Vault secret
-- 'healthcheck_ping_url' (e.g. a healthchecks.io check with period 1 h and
-- grace 1 h). A failing report goes to '<url>/fail', which alerts at once; if
-- the database, pg_cron or pg_net stops, the pings stop and the monitor alerts
-- when the grace period runs out. Until that secret exists this job does
-- nothing.
select cron.unschedule(jobid) from cron.job where jobname = 'health-heartbeat';

select cron.schedule(
  'health-heartbeat',
  '23 * * * *',
  $$
  select net.http_post(
    url := s.decrypted_secret || case when (h ->> 'ok')::boolean then '' else '/fail' end,
    headers := jsonb_build_object('Content-Type', 'application/json'),
    body := h
  )
  from vault.decrypted_secrets s, public.db_health() as h
  where s.name = 'healthcheck_ping_url';
  $$
);
