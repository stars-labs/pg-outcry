-- Automated storage housekeeping to keep hosted Free-Tier / demo deployments
-- well inside disk quotas despite high-frequency pg_cron polling and 5-second
-- market-maker quote replacement.
--
-- Two main unbounded growth vectors exist when the exchange runs 24/7:
--   1. cron.job_run_details (~70,000 rows/day across 18+ sub-minute jobs).
--   2. Zero-fill CANCELLED trade_order rows (~172,800 rows/day when mm-tick
--      cancels and replaces a 10-level ladder every 5 seconds).
--
-- Filled / partially-filled orders (referenced by `trade`), open orders, stop
-- orders, ledger transfers, wallet requests, and admin_audit_log are NEVER
-- touched, so all 7 core & custody reconciliation invariants remain intact.

create index if not exists trade_order_cancelled_prune_idx
  on trade_order (updated_at)
  where status = 'CANCELLED';

-- Reclaim dead tuples aggressively on hot-path tables updated every few seconds.
alter table trade_order      set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_threshold = 50, autovacuum_analyze_scale_factor = 0.02);
alter table book_order       set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_threshold = 50, autovacuum_analyze_scale_factor = 0.02);
alter table price_level      set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_threshold = 50, autovacuum_analyze_scale_factor = 0.02);
alter table mm_state         set (autovacuum_vacuum_scale_factor = 0.01, autovacuum_vacuum_threshold = 20, autovacuum_analyze_scale_factor = 0.02);
alter table perp_market      set (autovacuum_vacuum_scale_factor = 0.01, autovacuum_vacuum_threshold = 20, autovacuum_analyze_scale_factor = 0.02);
alter table currency_account set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_threshold = 50, autovacuum_analyze_scale_factor = 0.02);

create or replace function prune_storage_bloat(
    cron_retain        interval default interval '6 hours',
    maker_order_retain interval default interval '15 minutes',
    user_order_retain  interval default interval '2 hours',
    batch_limit        int      default 10000)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public, pg_temp
as $$
declare
  n_cron   int := 0;
  n_http   int := 0;
  n_orders int := 0;
begin
  if batch_limit is null or batch_limit <= 0 then
    raise exception 'invalid_batch_limit: %', batch_limit;
  end if;

  if not pg_try_advisory_xact_lock(hashtext('prune_storage_bloat')) then
    return jsonb_build_object('skipped', true);
  end if;

  -- 1. Prune old pg_cron execution logs if pg_cron is installed and deletable.
  if to_regclass('cron.job_run_details') is not null then
    begin
      execute
        'with victim as (
           select ctid from cron.job_run_details
            where end_time < now() - $1
            limit $2
         )
         delete from cron.job_run_details d using victim v where d.ctid = v.ctid'
      using cron_retain, batch_limit;
      get diagnostics n_cron = row_count;
    exception when insufficient_privilege then
      n_cron := 0;
    end;
  end if;

  -- 2. Prune transient pg_net HTTP response cache if pg_net is present.
  if to_regclass('net._http_response') is not null then
    begin
      execute
        'with victim as (
           select ctid from net._http_response
            where created < now() - $1
            limit $2
         )
         delete from net._http_response r using victim v where r.ctid = v.ctid'
      using cron_retain, batch_limit;
      get diagnostics n_http = row_count;
    exception when others then
      n_http := 0;
    end;
  end if;

  -- 3. Prune zero-fill CANCELLED orders that have no trade, book, or stop reference.
  with maker_accts as (
    select distinct ia.id
      from mm_config mc
      join instrument_account ia on ia.app_entity_id = mc.maker_entity_id
     where mc.maker_entity_id is not null
  ),
  victim as (
    select o.id
      from trade_order o
     where o.status = 'CANCELLED'
       and o.updated_at < now() - case
             when o.instrument_account_id in (select id from maker_accts) then maker_order_retain
             else user_order_retain
           end
       and not exists (
             select 1 from trade t
              where t.buyer_order_id = o.id
                 or t.seller_order_id = o.id
                 or t.taker_order_id = o.id)
       and not exists (select 1 from book_order b where b.trade_order_id = o.id)
       and not exists (select 1 from stop_order s where s.trade_order_id = o.id)
     order by o.updated_at
     limit batch_limit
  )
  delete from trade_order o
   using victim v
   where o.id = v.id;
  get diagnostics n_orders = row_count;

  return jsonb_build_object(
    'cron_runs_deleted',        n_cron,
    'http_responses_deleted',   n_http,
    'cancelled_orders_deleted', n_orders
  );
end $$;

create or replace function admin_prune_storage(
    cron_retain_hours    numeric default 6,
    order_retain_minutes numeric default 15,
    batch_limit_param    int     default 25000)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public, pg_temp
as $$
declare
  res jsonb;
begin
  perform require_admin_permission('market.write');
  res := prune_storage_bloat(
    make_interval(secs => greatest(0, cron_retain_hours * 3600)),
    make_interval(secs => greatest(0, order_retain_minutes * 60)),
    make_interval(secs => greatest(0, order_retain_minutes * 60)),
    batch_limit_param
  );
  insert into admin_audit_log(action, target, detail)
    values ('PRUNE_STORAGE', 'storage_housekeeping', res);
  return res;
end $$;

do $$
begin
  begin perform cron.unschedule('prune-storage-bloat'); exception when others then null; end;
  perform cron.schedule('prune-storage-bloat', '*/15 * * * *', 'select prune_storage_bloat()');
exception when undefined_function or invalid_schema_name then
  raise warning 'pg_cron unavailable: schedule prune_storage_bloat() externally';
end $$;

revoke execute on function prune_storage_bloat(interval, interval, interval, int)
  from public, anon, authenticated;
grant execute on function prune_storage_bloat(interval, interval, interval, int)
  to service_role;

revoke execute on function admin_prune_storage(numeric, numeric, int)
  from public, anon;
grant execute on function admin_prune_storage(numeric, numeric, int)
  to authenticated, service_role;

comment on function prune_storage_bloat(interval, interval, interval, int) is
  'Bounded-batch cleanup of aged cron.job_run_details, pg_net responses, and zero-fill CANCELLED trade_order rows.';
