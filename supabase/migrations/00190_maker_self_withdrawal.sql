-- Maker exit is atomic: stop quotes, release holds, debit, and queue payment.
create or replace function mm_quote(instrument_param text) returns text
  language plpgsql security definer set search_path = public, pg_temp as $$
declare
  cfg mm_config%rowtype; st mm_state%rowtype; inst instrument%rowtype; acct text;
  mid numeric; res numeric; skew numeric; off numeric; px numeric; sz numeric; budget numeric;
  bids jsonb := '[]'; asks jsonb := '[]'; i int;
begin
  select * into cfg from mm_config where instrument = instrument_param for update;
  if not found then raise exception 'mm_not_configured: %', instrument_param; end if;
  select * into inst from instrument where name = instrument_param;
  if cfg.maker_entity_id is not null then perform mm_cancel_quotes(instrument_param, cfg.maker_entity_id); end if;
  select * into st from mm_state where instrument = instrument_param for update;

  if not cfg.enabled or not inst.enabled then
    update mm_state set status = 'disabled', quoted_bid = null, quoted_ask = null, updated_at = now()
     where instrument = instrument_param;
    return 'disabled';
  end if;
  acct := mm_account(cfg.maker_entity_id);
  if acct is null then
    update mm_state set status = 'paused', reason = 'no_maker_account',
           quoted_bid = null, quoted_ask = null, updated_at = now()
     where instrument = instrument_param;
    return 'paused';
  end if;
  if st.ref_at is null or st.ref_at < now() - make_interval(secs => cfg.max_ref_age_s) then
    update mm_state set status = 'paused', reason = coalesce(reason, 'reference_stale'),
           quoted_bid = null, quoted_ask = null, updated_at = now()
     where instrument = instrument_param;
    return 'paused';
  end if;
  if st.reason like 'reference_jump%' then
    update mm_state set status = 'paused', quoted_bid = null, quoted_ask = null, updated_at = now()
     where instrument = instrument_param;
    return 'paused';
  end if;

  -- inventory skew: long -> shift quotes down to sell, short -> up to buy
  skew := greatest(-1, least(1,
            (mm_free_balance(cfg.maker_entity_id, inst.base_currency) - cfg.target_base) / cfg.max_skew_base));
  mid := (st.ref_bid + st.ref_ask) / 2;
  res := mid * (1 - skew * cfg.skew_bps / 10000);

  budget := mm_free_balance(cfg.maker_entity_id, inst.quote_currency);
  if skew < 1 then
    for i in 0 .. cfg.levels - 1 loop
      off := (cfg.half_spread_bps + i * cfg.level_step_bps) / 10000;
      px  := trunc(res * (1 - off), cfg.price_decimals);
      sz  := round(cfg.level_size * (1 + i * cfg.size_growth), cfg.amount_decimals);
      exit when px <= 0 or px * sz > budget;
      budget := budget - px * sz;
      bids := bids || jsonb_build_object('type','LIMIT','side','BUY','price',px,'amount',sz,'tif','GTC');
    end loop;
    -- a bid through a mispriced user ask fills here: that is the arbitrage leg
    if jsonb_array_length(bids) > 0 then perform submit_orders(acct, instrument_param, bids); end if;
  end if;

  budget := mm_free_balance(cfg.maker_entity_id, inst.base_currency);
  if skew > -1 then
    for i in 0 .. cfg.levels - 1 loop
      off := (cfg.half_spread_bps + i * cfg.level_step_bps) / 10000;
      px  := round(ceil(res * (1 + off) * power(10::numeric, cfg.price_decimals)) / power(10::numeric, cfg.price_decimals),
                   cfg.price_decimals);
      sz  := round(cfg.level_size * (1 + i * cfg.size_growth), cfg.amount_decimals);
      exit when sz > budget;
      budget := budget - sz;
      asks := asks || jsonb_build_object('type','LIMIT','side','SELL','price',px,'amount',sz,'tif','GTC');
    end loop;
    if jsonb_array_length(asks) > 0 then perform submit_orders(acct, instrument_param, asks); end if;
  end if;

  update mm_state set
    status     = case when jsonb_array_length(bids) + jsonb_array_length(asks) > 0 then 'quoting' else 'paused' end,
    reason     = case when jsonb_array_length(bids) + jsonb_array_length(asks) > 0 then null else 'no_balance' end,
    quoted_bid = (bids->0->>'price')::numeric,
    quoted_ask = (asks->0->>'price')::numeric,
    base_free  = mm_free_balance(cfg.maker_entity_id, inst.base_currency) + coalesce((select sum((a->>'amount')::numeric) from jsonb_array_elements(asks) a), 0),
    quote_free = mm_free_balance(cfg.maker_entity_id, inst.quote_currency) + coalesce((select sum((b->>'amount')::numeric * (b->>'price')::numeric) from jsonb_array_elements(bids) b), 0),
    updated_at = now()
  where instrument = instrument_param;
  return case when jsonb_array_length(bids) + jsonb_array_length(asks) > 0 then 'quoting' else 'paused' end;
end $$;

create or replace function request_withdrawal_to(
    currency_param text, amount_param numeric, to_address_param text,
    idempotency_key_param text default null)
  returns text language plpgsql security definer set search_path = public, pg_temp
as $$
declare
  eid bigint := current_app_entity_id();
  ca currency_account%rowtype; req text;
  win int; lim numeric; used numeric;
  maker boolean := false; pair record; pub text; tr text;
begin
  if eid is null then raise exception 'not_authenticated'; end if;
  perform assert_entity_active(eid);
  if amount_param <= 0 then raise exception 'amount_must_be_positive'; end if;

  -- Serialize requests before checking replay and rolling limits.
  perform 1 from app_entity where id = eid for update;

  -- idempotency replay
  if idempotency_key_param is not null then
    select pub_id into req from wallet_request
      where app_entity_id = eid and idempotency_key = idempotency_key_param;
    if found then return req; end if;
  end if;

  -- address must be whitelisted and past its cooling period
  if not exists (select 1 from withdrawal_address w
                 where w.app_entity_id = eid and w.currency = currency_param
                   and w.address = to_address_param and w.removed_at is null
                   and w.active_at <= now()) then
    raise exception 'address_not_whitelisted_or_cooling: %', to_address_param;
  end if;

  -- rolling-window limit (counts pending + completed requests in the window)
  select window_hours, max_amount into win, lim from withdrawal_limit where currency = currency_param;
  if lim is not null then
    select coalesce(sum(amount), 0) into used from wallet_request
      where app_entity_id = eid and direction = 'WITHDRAWAL' and currency = currency_param
        and status <> 'REJECTED' and created_at > now() - make_interval(hours => win);
    if used + amount_param > lim then
      raise exception 'withdrawal_limit_exceeded: % + % > % per %h',
        used, amount_param, lim, win;
    end if;
  end if;

  -- Lock the configuration rows shared with the quote worker before freeing
  -- reservations. All changes roll back if the withdrawal cannot be accepted.
  for pair in select instrument from mm_config
      where maker_entity_id = eid order by instrument for update loop
    maker := true;
    update mm_config set enabled = false, updated_at = now()
      where instrument = pair.instrument;
    perform mm_quote(pair.instrument);
  end loop;
  if maker then perform _mm_sync_schedule(); end if;

  select * into ca from currency_account where app_entity_id = eid and currency_name = currency_param for update;
  if not found then raise exception 'no_currency_account: %', currency_param; end if;
  if ca.amount - ca.amount_reserved < amount_param then
    raise exception 'insufficient_available_balance: available %, requested %',
      ca.amount - ca.amount_reserved, amount_param;
  end if;

  insert into wallet_request(app_entity_id, direction, currency, amount, idempotency_key, to_address)
    values (eid, 'WITHDRAWAL', currency_param, amount_param, idempotency_key_param, to_address_param)
    returning pub_id into req;

  update currency_account
    set amount_reserved = amount_reserved + amount_param, updated_at = current_timestamp
    where id = ca.id;
  if maker then
    -- Debit through the same ledger path as administrator approval, without
    -- giving the caller any administrator permission.
    select pub_id into pub from app_entity where id = eid;
    update currency_account
      set amount_reserved = amount_reserved - amount_param, updated_at = now()
      where id = ca.id;
    tr := create_transfer('WITHDRAWAL', pub, amount_param, currency_param,
                          'MASTER', 'wallet:' || req, 'wallet withdrawal');
    update wallet_request set status = 'APPROVED', transfer_pub_id = tr,
      note = 'Market maker self-service withdrawal', resolved_at = now()
      where pub_id = req;
    insert into admin_audit_log(action, target, detail)
      values ('MM_SELF_WITHDRAWAL', req, jsonb_build_object(
        'entity', pub, 'currency', currency_param, 'amount', amount_param));
  end if;
  return req;
end $$;
