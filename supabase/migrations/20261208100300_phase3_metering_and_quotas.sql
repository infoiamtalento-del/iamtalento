-- =====================================================================
-- PHASE 3: Usage Metering, Atomic Quota Reserve/Commit/Release,
--          Prepaid Usage Credit Ledger, Entitlement Resolver & Alerts
-- Migration: 20261208100300_phase3_metering_and_quotas.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Usage Credit Balance & Audited Credit Grant RPCs
--    (Strictly separate from monetary public.wallet_accounts!)
-- ---------------------------------------------------------------------
create or replace function public.get_usage_credit_balance(
  p_tenant_id uuid,
  p_feature_id uuid
)
returns numeric
language sql
stable
security definer
set search_path = public
as $$
  select greatest(0::numeric, coalesce(sum(
    case
      when l.entry_type in ('grant', 'refund', 'adjustment')
           and (l.expires_at is null or l.expires_at > now())
        then l.quantity
      when l.entry_type in ('consume', 'expire')
        then -l.quantity
      else 0::numeric
    end
  ), 0::numeric))
  from public.usage_credit_accounts a
  join public.usage_credit_ledger l on l.account_id = a.id
  where a.tenant_id = p_tenant_id
    and a.feature_id = p_feature_id
$$;
revoke all on function public.get_usage_credit_balance(uuid, uuid) from public, anon;
grant execute on function public.get_usage_credit_balance(uuid, uuid) to authenticated, service_role;

create or replace function public.admin_grant_usage_credits(
  p_tenant_id uuid,
  p_feature_key text,
  p_quantity numeric,
  p_reason text,
  p_source_type text default 'admin_grant',
  p_source_id text default null,
  p_expires_at timestamptz default null,
  p_idempotency_key text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _feat public.commercial_features;
  _acct_id uuid;
  _key text := coalesce(nullif(trim(p_idempotency_key), ''), 'credit:' || gen_random_uuid()::text);
  _existing bigint;
  _ledger_id bigint;
  _bal numeric;
begin
  if auth.role() <> 'service_role'
     and not public.has_platform_permission('platform.billing.adjust')
     and not public.has_platform_permission('platform.entitlement.override') then
    raise exception 'Unauthorized: platform credit grant permission required' using errcode = '42501';
  end if;
  if p_quantity is null or p_quantity <= 0 then
    raise exception 'Credit quantity must be positive' using errcode = '22023';
  end if;
  if length(trim(coalesce(p_reason, ''))) < 3 then
    raise exception 'A reason is required for usage credit grants' using errcode = '22023';
  end if;

  select * into _feat from public.commercial_features where feature_key = trim(p_feature_key);
  if not found then
    raise exception 'Commercial feature % not found', p_feature_key using errcode = 'P0002';
  end if;

  select id into _existing from public.usage_credit_ledger where idempotency_key = _key;
  if found then
    _bal := public.get_usage_credit_balance(p_tenant_id, _feat.id);
    return jsonb_build_object('duplicate', true, 'ledger_id', _existing, 'balance', _bal);
  end if;

  insert into public.usage_credit_accounts (tenant_id, feature_id, unit_key)
  values (p_tenant_id, _feat.id, coalesce(_feat.unit_key, 'unit'))
  on conflict (tenant_id, feature_id, unit_key) do nothing;

  select id into _acct_id
  from public.usage_credit_accounts
  where tenant_id = p_tenant_id and feature_id = _feat.id
  limit 1;

  insert into public.usage_credit_ledger (
    account_id, entry_type, quantity, source_type, source_id, idempotency_key,
    expires_at, created_by, reason
  )
  values (
    _acct_id, 'grant', p_quantity, coalesce(p_source_type, 'admin_grant'), p_source_id, _key,
    p_expires_at, auth.uid(), trim(p_reason)
  )
  returning id into _ledger_id;

  _bal := public.get_usage_credit_balance(p_tenant_id, _feat.id);

  perform public._write_commercial_audit(
    case when auth.role() = 'service_role' then 'system' else 'platform' end,
    p_tenant_id, 'credits.granted', 'usage_credit_ledger', _ledger_id::text,
    p_reason, null, jsonb_build_object('feature_key', _feat.feature_key, 'quantity', p_quantity, 'balance_after', _bal, 'expires_at', p_expires_at)
  );

  return jsonb_build_object('duplicate', false, 'ledger_id', _ledger_id, 'account_id', _acct_id, 'balance', _bal);
end $$;
revoke all on function public.admin_grant_usage_credits(uuid, text, numeric, text, text, text, timestamptz, text) from public, anon;
grant execute on function public.admin_grant_usage_credits(uuid, text, numeric, text, text, text, timestamptz, text) to authenticated, service_role;

-- Admin: Create Audited Temporary Feature/Limit Override
create or replace function public.admin_create_tenant_feature_override(
  p_tenant_id uuid,
  p_feature_key text,
  p_enabled boolean default null,
  p_limit_quantity numeric default null,
  p_limit_policy text default null,
  p_reason text default null,
  p_ticket_reference text default null,
  p_expires_at timestamptz default null
)
returns public.tenant_feature_overrides
language plpgsql
security definer
set search_path = public
as $$
declare
  _feat public.commercial_features;
  _row public.tenant_feature_overrides;
begin
  if not public.has_platform_permission('platform.entitlement.override') then
    raise exception 'Unauthorized: platform.entitlement.override required' using errcode = '42501';
  end if;
  if length(trim(coalesce(p_reason, ''))) < 3 then
    raise exception 'Reason is required for entitlement override' using errcode = '22023';
  end if;

  select * into _feat from public.commercial_features where feature_key = trim(p_feature_key);
  if not found then raise exception 'Commercial feature % not found', p_feature_key using errcode = 'P0002'; end if;

  insert into public.tenant_feature_overrides (
    tenant_id, feature_id, enabled, limit_quantity, limit_policy, reason,
    ticket_reference, starts_at, expires_at, created_by, approved_by
  )
  values (
    p_tenant_id, _feat.id, p_enabled, p_limit_quantity, p_limit_policy, trim(p_reason),
    nullif(trim(coalesce(p_ticket_reference, '')), ''), now(), p_expires_at, auth.uid(), auth.uid()
  )
  returning * into _row;

  perform public._write_commercial_audit(
    'platform', p_tenant_id, 'entitlement.override_created', 'tenant_feature_overrides', _row.id::text,
    p_reason, null, to_jsonb(_row)
  );
  return _row;
end $$;
revoke all on function public.admin_create_tenant_feature_override(uuid, text, boolean, numeric, text, text, text, timestamptz) from public, anon;
grant execute on function public.admin_create_tenant_feature_override(uuid, text, boolean, numeric, text, text, text, timestamptz) to authenticated;

-- ---------------------------------------------------------------------
-- 2. Authoritative Server-Side Entitlement & Quota Resolver
-- ---------------------------------------------------------------------
create or replace function public.resolve_tenant_entitlement(
  p_tenant_id uuid,
  p_feature_key text
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _tenant public.tenant_organizations;
  _feat public.commercial_features;
  _sub public.commercial_subscriptions;
  _ov public.tenant_feature_overrides;
  _period_start timestamptz := date_trunc('month', now());
  _period_end timestamptz := date_trunc('month', now()) + interval '1 month';
  _included numeric := 0;
  _hard_limit numeric := null;
  _grace numeric := 0;
  _limit_policy text := 'hard_stop';
  _allowed boolean := false;
  _source text := 'none';
  _reason text := 'No active commercial entitlement for feature';
  _used numeric := 0;
  _reserved numeric := 0;
  _overage numeric := 0;
  _credits numeric := 0;
  _remaining numeric := 0;
  _rc_found boolean := false;
  _addon_included numeric := 0;
  _contract_ov record;
begin
  if auth.role() <> 'service_role'
     and not public.is_tenant_member(p_tenant_id)
     and not public.has_platform_permission('platform.tenant.commercial.read')
     and not public.has_platform_permission('platform.usage.read') then
    raise exception 'Unauthorized to inspect tenant entitlements' using errcode = '42501';
  end if;

  select * into _tenant from public.tenant_organizations where id = p_tenant_id;
  if not found then
    return jsonb_build_object('allowed', false, 'reason', 'Tenant organization not found', 'source', 'none');
  end if;
  if not _tenant.is_active then
    return jsonb_build_object('allowed', false, 'reason', 'Tenant organization is inactive/suspended', 'source', 'tenant_status');
  end if;

  select * into _feat from public.commercial_features where feature_key = trim(p_feature_key);
  if not found then
    return jsonb_build_object('allowed', false, 'reason', format('Feature %s is not registered', p_feature_key), 'source', 'catalog');
  end if;
  if _feat.status <> 'active' then
    return jsonb_build_object('allowed', false, 'reason', format('Feature %s is %s', p_feature_key, _feat.status), 'source', 'catalog');
  end if;

  -- Active primary subscription
  select * into _sub
  from public.commercial_subscriptions
  where tenant_id = p_tenant_id
    and is_primary = true
    and status in ('trialing', 'active', 'past_due', 'grace_period', 'cancel_at_period_end')
  order by created_at desc
  limit 1;

  if found then
    _period_start := coalesce(_sub.current_period_start, _period_start);
    _period_end := coalesce(_sub.current_period_end, _period_end);

    -- Check base plan rate card for this feature
    select
      true,
      rc.included_quantity,
      rc.hard_limit_quantity,
      rc.grace_quantity,
      rc.limit_policy
    into _rc_found, _included, _hard_limit, _grace, _limit_policy
    from public.pricing_rate_cards rc
    where rc.product_version_id = _sub.plan_product_version_id
      and rc.feature_id = _feat.id
    order by rc.sort_order asc
    limit 1;

    if _rc_found then
      _allowed := true;
      _source := 'subscription:' || _sub.id::text;
      _reason := 'Granted by active commercial subscription plan version';
    end if;

    -- Add active subscription add-on items targeting this feature
    select coalesce(sum(rc.included_quantity * si.quantity), 0)
    into _addon_included
    from public.commercial_subscription_items si
    join public.pricing_rate_cards rc on rc.id = si.rate_card_id
    where si.subscription_id = _sub.id
      and si.status = 'active'
      and si.starts_at <= now()
      and (si.ends_at is null or si.ends_at > now())
      and rc.feature_id = _feat.id;

    if _addon_included > 0 then
      _included := _included + _addon_included;
      if _hard_limit is not null then _hard_limit := _hard_limit + _addon_included; end if;
      _allowed := true;
      if _source = 'none' then _source := 'subscription_addon'; _reason := 'Granted by active subscription add-on'; end if;
    end if;

    -- Apply active negotiated contract overrides if subscription is linked to a contract
    if _sub.contract_id is not null then
      for _contract_ov in
        select o.*
        from public.tenant_pricing_overrides o
        join public.tenant_pricing_contracts c on c.id = o.contract_id
        where c.id = _sub.contract_id
          and c.status = 'active'
          and c.starts_at <= now() and (c.ends_at is null or c.ends_at > now())
          and o.feature_id = _feat.id
          and o.effective_from <= now() and (o.effective_until is null or o.effective_until > now())
        order by o.created_at asc
      loop
        if _contract_ov.override_type = 'included_quantity' then
          _included := (_contract_ov.value_json #>> '{}')::numeric;
          _allowed := true;
          _source := 'contract:' || _sub.contract_id::text;
          _reason := 'Included allowance overridden by negotiated customer contract';
        elsif _contract_ov.override_type = 'hard_limit' then
          _hard_limit := nullif(_contract_ov.value_json #>> '{}', '')::numeric;
          _source := 'contract:' || _sub.contract_id::text;
        elsif _contract_ov.override_type = 'limit_policy' then
          _limit_policy := _contract_ov.value_json #>> '{}';
        elsif _contract_ov.override_type = 'boolean_access' then
          _allowed := (_contract_ov.value_json #>> '{}')::boolean;
          _source := 'contract:' || _sub.contract_id::text;
          _reason := 'Access determined by negotiated customer contract';
        end if;
      end loop;
    end if;
  end if;

  -- Prepaid usage credits (independent of subscription)
  _credits := public.get_usage_credit_balance(p_tenant_id, _feat.id);
  if _credits > 0 and not _allowed then
    _allowed := true;
    _limit_policy := 'prepaid_only';
    _source := 'prepaid_credits';
    _reason := 'Granted by available prepaid usage credits';
  end if;

  -- Highest precedence: active non-expired tenant_feature_overrides
  select * into _ov
  from public.tenant_feature_overrides
  where tenant_id = p_tenant_id
    and feature_id = _feat.id
    and starts_at <= now()
    and (expires_at is null or expires_at > now())
  order by created_at desc
  limit 1;

  if found then
    if _ov.enabled is not null then
      _allowed := _ov.enabled;
    end if;
    if _ov.limit_quantity is not null then
      _included := _ov.limit_quantity;
      _hard_limit := _ov.limit_quantity;
      if _ov.enabled is null then _allowed := true; end if;
    end if;
    if _ov.limit_policy is not null then
      _limit_policy := _ov.limit_policy;
    end if;
    _source := 'override:' || _ov.id::text;
    _reason := 'Active administrative override (' || _ov.reason || ')';
  end if;

  -- Current period aggregate consumption
  select
    coalesce(used_quantity, 0),
    coalesce(reserved_quantity, 0),
    coalesce(overage_quantity, 0)
  into _used, _reserved, _overage
  from public.usage_period_aggregates
  where tenant_id = p_tenant_id
    and feature_id = _feat.id
    and period_start = _period_start
    and period_end = _period_end
    and unit_key = coalesce(_feat.unit_key, 'unit')
  limit 1;

  _used := coalesce(_used, 0);
  _reserved := coalesce(_reserved, 0);
  _overage := coalesce(_overage, 0);

  if _limit_policy = 'unlimited' then
    _remaining := null;
  elsif _limit_policy = 'prepaid_only' then
    _remaining := greatest(0, _credits - _reserved);
  else
    -- Plan allowance remaining + unconsumed prepaid credits - active reservations
    -- (avoids double-counting units already consumed from prepaid credits)
    _remaining := greatest(0, greatest(0, coalesce(_hard_limit, _included) - _used) + _credits - _reserved);
  end if;

  return jsonb_build_object(
    'allowed', _allowed,
    'reason', _reason,
    'source', _source,
    'tenant_id', p_tenant_id,
    'feature_id', _feat.id,
    'feature_key', _feat.feature_key,
    'entitlement_type', _feat.entitlement_type,
    'unit_key', coalesce(_feat.unit_key, 'unit'),
    'limit_policy', _limit_policy,
    'included_quantity', _included,
    'hard_limit_quantity', _hard_limit,
    'grace_quantity', _grace,
    'credit_balance', _credits,
    'used_quantity', _used,
    'reserved_quantity', _reserved,
    'overage_quantity', _overage,
    'remaining_quantity', _remaining,
    'period_start', _period_start,
    'period_end', _period_end
  );
end $$;
revoke all on function public.resolve_tenant_entitlement(uuid, text) from public, anon;
grant execute on function public.resolve_tenant_entitlement(uuid, text) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 3. Internal Alert Dispatcher (50 / 80 / 90 / 100% deduped per period)
-- ---------------------------------------------------------------------
create unique index if not exists uq_notifications_dedupe_key
  on public.notifications (user_id, (data ->> 'dedupe_key'))
  where (data ? 'dedupe_key');

create or replace function public._dispatch_usage_alerts(
  p_tenant_id uuid,
  p_feature_id uuid,
  p_feature_key text,
  p_used numeric,
  p_included numeric,
  p_period_start timestamptz
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  _pct numeric;
  _rule record;
  _owner record;
begin
  if coalesce(p_included, 0) <= 0 then return; end if;
  _pct := round((p_used / p_included) * 100.0, 2);

  for _rule in
    select * from public.usage_alert_rules
    where is_active = true
      and (tenant_id is null or tenant_id = p_tenant_id)
      and (feature_id is null or feature_id = p_feature_id)
      and _pct >= threshold_percent
    order by threshold_percent desc
  loop
    for _owner in
      select m.user_id
      from public.tenant_memberships m
      where m.tenant_id = p_tenant_id and m.status = 'active' and m.role in ('owner', 'admin')
    loop
      insert into public.notifications (user_id, kind, title, body, link, data)
      values (
        _owner.user_id,
        'billing_alert',
        format('Usage alert (%s%%): %s', _rule.threshold_percent::int, p_feature_key),
        format('Your organization has consumed %s of %s included units (%s%%) for %s in the current billing period.',
               round(p_used, 2), round(p_included, 2), round(_pct, 1), p_feature_key),
        '/talento-pro?view=payment-history&role=employer',
        jsonb_build_object(
          'dedupe_key', format('usage_alert:%s:%s:%s:%s', p_tenant_id, p_feature_id, to_char(p_period_start, 'YYYYMMDD'), _rule.threshold_percent::int),
          'tenant_id', p_tenant_id,
          'feature_key', p_feature_key,
          'threshold_percent', _rule.threshold_percent
        )
      )
      on conflict do nothing;
    end loop;
  end loop;
end $$;
revoke all on function public._dispatch_usage_alerts(uuid, uuid, text, numeric, numeric, timestamptz) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4. Atomic Quota Reservation / Commit / Release / Expiry Sweeper
-- ---------------------------------------------------------------------
create or replace function public.reserve_tenant_quota(
  p_tenant_id uuid,
  p_feature_key text,
  p_quantity numeric,
  p_reservation_key text,
  p_resource_type text default null,
  p_resource_id text default null,
  p_ttl_seconds int default 900
)
returns public.usage_quota_reservations
language plpgsql
security definer
set search_path = public
as $$
declare
  _existing public.usage_quota_reservations;
  _ent jsonb;
  _feat_id uuid;
  _meter_id uuid;
  _unit_key text;
  _p_start timestamptz;
  _p_end timestamptz;
  _agg public.usage_period_aggregates;
  _policy text;
  _included numeric;
  _hard_limit numeric;
  _grace numeric;
  _credits numeric;
  _available numeric;
  _expired_qty numeric := 0;
  _res public.usage_quota_reservations;
begin
  if auth.role() <> 'service_role' and not public.is_tenant_member(p_tenant_id) and not public.is_admin() then
    raise exception 'Unauthorized: active membership required to reserve tenant quota' using errcode = '42501';
  end if;
  if p_quantity is null or p_quantity <= 0 then
    raise exception 'Reservation quantity must be positive' using errcode = '22023';
  end if;

  -- Idempotency check
  select * into _existing from public.usage_quota_reservations where reservation_key = p_reservation_key;
  if found then
    return _existing;
  end if;

  _ent := public.resolve_tenant_entitlement(p_tenant_id, p_feature_key);
  if not coalesce((_ent ->> 'allowed')::boolean, false) then
    raise exception 'Entitlement denied for %: %', p_feature_key, (_ent ->> 'reason') using errcode = 'P0402';
  end if;

  _feat_id := (_ent ->> 'feature_id')::uuid;
  select meter_id into _meter_id from public.commercial_features where id = _feat_id;
  _unit_key := coalesce(_ent ->> 'unit_key', 'unit');
  _p_start := (_ent ->> 'period_start')::timestamptz;
  _p_end := (_ent ->> 'period_end')::timestamptz;
  _policy := _ent ->> 'limit_policy';
  _included := coalesce((_ent ->> 'included_quantity')::numeric, 0);
  _hard_limit := nullif(_ent ->> 'hard_limit_quantity', '')::numeric;
  _grace := coalesce((_ent ->> 'grace_quantity')::numeric, 0);

  -- Ensure period aggregate row exists and acquire EXCLUSIVE row lock for this (tenant, feature, period)
  insert into public.usage_period_aggregates (
    tenant_id, feature_id, meter_id, period_start, period_end, unit_key, included_quantity
  )
  values (p_tenant_id, _feat_id, _meter_id, _p_start, _p_end, _unit_key, _included)
  on conflict (tenant_id, feature_id, period_start, period_end, unit_key) do update
    set included_quantity = excluded.included_quantity;

  select * into _agg
  from public.usage_period_aggregates
  where tenant_id = p_tenant_id
    and feature_id = _feat_id
    and period_start = _p_start
    and period_end = _p_end
    and unit_key = _unit_key
  for update;

  -- Lazily reclaim expired reservations for this (tenant, feature, period) under lock
  with expired as (
    update public.usage_quota_reservations
    set status = 'expired', updated_at = now()
    where tenant_id = p_tenant_id
      and feature_id = _feat_id
      and period_start = _p_start
      and period_end = _p_end
      and status = 'reserved'
      and expires_at <= now()
    returning requested_quantity
  )
  select coalesce(sum(requested_quantity), 0) into _expired_qty from expired;

  if _expired_qty > 0 then
    update public.usage_period_aggregates
    set reserved_quantity = greatest(0, reserved_quantity - _expired_qty), updated_at = now()
    where id = _agg.id
    returning * into _agg;
  end if;

  -- Recompute credit balance under lock
  _credits := public.get_usage_credit_balance(p_tenant_id, _feat_id);

  if _policy = 'prepaid_only' then
    _available := _credits - _agg.reserved_quantity;
    if _available < p_quantity then
      raise exception 'Insufficient prepaid usage credits for % (available: %, requested: %)',
        p_feature_key, greatest(0, _available), p_quantity using errcode = 'P0402';
    end if;
  elsif _policy = 'hard_stop' then
    _available := greatest(0, coalesce(_hard_limit, _included) - _agg.used_quantity) + _credits - _agg.reserved_quantity;
    if _available < p_quantity then
      raise exception 'Plan hard limit reached for % (available: %, used: %, reserved: %)',
        p_feature_key, greatest(0, _available), _agg.used_quantity, _agg.reserved_quantity using errcode = 'P0402';
    end if;
  elsif _policy = 'grace_allowance' then
    _available := greatest(0, coalesce(_hard_limit, _included) + _grace - _agg.used_quantity) + _credits - _agg.reserved_quantity;
    if _available < p_quantity then
      raise exception 'Grace allowance exhausted for % (available: %)', p_feature_key, greatest(0, _available) using errcode = 'P0402';
    end if;
  elsif _policy in ('soft_limit', 'bill_overage') then
    if _hard_limit is not null then
      _available := greatest(0, _hard_limit - _agg.used_quantity) + _credits - _agg.reserved_quantity;
      if _available < p_quantity then
        raise exception 'Maximum spend/usage cap reached for % (available: %)', p_feature_key, greatest(0, _available) using errcode = 'P0402';
      end if;
    end if;
  end if;

  update public.usage_period_aggregates
  set reserved_quantity = reserved_quantity + p_quantity, updated_at = now()
  where id = _agg.id;

  insert into public.usage_quota_reservations (
    tenant_id, feature_id, period_start, period_end, reservation_key,
    requested_quantity, status, actor_user_id, resource_type, resource_id, expires_at
  )
  values (
    p_tenant_id, _feat_id, _p_start, _p_end, p_reservation_key,
    p_quantity, 'reserved', auth.uid(), p_resource_type, p_resource_id,
    now() + make_interval(secs => greatest(30, coalesce(p_ttl_seconds, 900)))
  )
  returning * into _res;

  return _res;
end $$;
revoke all on function public.reserve_tenant_quota(uuid, text, numeric, text, text, text, int) from public, anon;
grant execute on function public.reserve_tenant_quota(uuid, text, numeric, text, text, text, int) to authenticated, service_role;

create or replace function public.commit_tenant_quota(
  p_reservation_id uuid,
  p_actual_quantity numeric default null,
  p_idempotency_key text default null,
  p_attributes jsonb default '{}'::jsonb,
  p_cost_minor bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _res public.usage_quota_reservations;
  _feat public.commercial_features;
  _meter public.usage_meters;
  _actual numeric;
  _evt_key text;
  _evt_id uuid;
  _agg public.usage_period_aggregates;
  _acct_id uuid;
  _ent jsonb;
  _policy text;
  _new_used numeric;
  _new_overage numeric;
  _prev_raw_overage numeric;
  _new_raw_overage numeric;
  _overage_delta numeric;
  _credit_bal numeric;
  _credits_to_consume numeric := 0;
  _billable_overage_delta numeric := 0;
begin
  select * into _res from public.usage_quota_reservations where id = p_reservation_id for update;
  if not found then raise exception 'Quota reservation not found' using errcode = 'P0002'; end if;

  if auth.role() <> 'service_role' and not public.is_tenant_member(_res.tenant_id) and not public.is_admin() then
    raise exception 'Unauthorized to commit quota reservation' using errcode = '42501';
  end if;

  if _res.status = 'committed' then
    return jsonb_build_object('already_committed', true, 'reservation_id', _res.id, 'usage_event_id', _res.usage_event_id);
  end if;
  if _res.status in ('released', 'expired') then
    raise exception 'Cannot commit reservation in status %', _res.status using errcode = '22023';
  end if;

  _actual := coalesce(p_actual_quantity, _res.requested_quantity);
  if _actual < 0 or _actual > _res.requested_quantity then
    raise exception 'Committed quantity (%) must be between 0 and requested quantity (%)', _actual, _res.requested_quantity using errcode = '22023';
  end if;

  select * into _feat from public.commercial_features where id = _res.feature_id;
  if _feat.meter_id is not null then
    select * into _meter from public.usage_meters where id = _feat.meter_id;
  end if;

  _evt_key := coalesce(nullif(trim(p_idempotency_key), ''), 'res:' || _res.id::text);

  insert into public.tenant_usage_events (
    event_id, idempotency_key, tenant_id, actor_user_id, subject_type, subject_id,
    feature_id, meter_id, event_name, quantity, unit_key, occurred_at, source_service,
    cost_amount_minor, currency, attributes
  )
  values (
    'evt_' || replace(gen_random_uuid()::text, '-', ''),
    _evt_key,
    _res.tenant_id,
    coalesce(_res.actor_user_id, auth.uid()),
    _res.resource_type,
    _res.resource_id,
    _res.feature_id,
    _feat.meter_id,
    coalesce(_meter.event_name, _feat.feature_key || '.used'),
    _actual,
    coalesce(_feat.unit_key, 'unit'),
    now(),
    'commercial-quota-engine',
    p_cost_minor,
    case when p_cost_minor is not null then 'INR' else null end,
    coalesce(p_attributes, '{}'::jsonb) || jsonb_build_object('reservation_id', _res.id)
  )
  on conflict (idempotency_key) do nothing
  returning id into _evt_id;

  if _evt_id is null then
    select id into _evt_id from public.tenant_usage_events where idempotency_key = _evt_key;
  end if;

  select * into _agg
  from public.usage_period_aggregates
  where tenant_id = _res.tenant_id
    and feature_id = _res.feature_id
    and period_start = _res.period_start
    and period_end = _res.period_end
    and unit_key = coalesce(_feat.unit_key, 'unit')
  for update;

  _new_used := _agg.used_quantity + _actual;

  -- Consume included plan units first; burn prepaid credits only for prepaid_only or over-included delta
  _ent := public.resolve_tenant_entitlement(_res.tenant_id, _feat.feature_key);
  _policy := _ent ->> 'limit_policy';
  _credit_bal := public.get_usage_credit_balance(_res.tenant_id, _res.feature_id);
  _prev_raw_overage := greatest(0, _agg.used_quantity - _agg.included_quantity);
  _new_raw_overage := greatest(0, _new_used - _agg.included_quantity);
  _overage_delta := greatest(0, _new_raw_overage - _prev_raw_overage);

  if _actual > 0 and _credit_bal > 0 then
    if _policy = 'prepaid_only' then
      _credits_to_consume := least(_actual, _credit_bal);
    else
      _credits_to_consume := least(_overage_delta, _credit_bal);
    end if;
  end if;

  if _credits_to_consume > 0 then
    select id into _acct_id from public.usage_credit_accounts
    where tenant_id = _res.tenant_id and feature_id = _res.feature_id limit 1;
    if _acct_id is not null then
      insert into public.usage_credit_ledger (
        account_id, entry_type, quantity, source_type, source_id, idempotency_key, created_by, reason
      )
      values (
        _acct_id, 'consume', _credits_to_consume, 'quota_reservation', _res.id::text,
        'consume:' || _res.id::text, coalesce(_res.actor_user_id, auth.uid()),
        'Consumed via ' || _feat.feature_key
      )
      on conflict (idempotency_key) do nothing;
    end if;
  end if;

  _billable_overage_delta := case
    when _policy = 'prepaid_only' then 0
    else greatest(0, _overage_delta - _credits_to_consume)
  end;
  _new_overage := _agg.overage_quantity + _billable_overage_delta;

  update public.usage_period_aggregates
  set
    reserved_quantity = greatest(0, reserved_quantity - _res.requested_quantity),
    used_quantity = _new_used,
    overage_quantity = _new_overage,
    updated_at = now()
  where id = _agg.id;

  update public.usage_quota_reservations
  set
    status = 'committed',
    committed_quantity = _actual,
    usage_event_id = _evt_id,
    updated_at = now()
  where id = _res.id;

  insert into public.commercial_outbox_events (aggregate_type, aggregate_id, event_type, payload, idempotency_key)
  values (
    'usage_event', _evt_id::text, 'usage.committed',
    jsonb_build_object('tenant_id', _res.tenant_id, 'feature_key', _feat.feature_key, 'quantity', _actual, 'reservation_id', _res.id),
    'outbox:usage:' || _evt_id::text
  )
  on conflict (idempotency_key) do nothing;

  perform public._dispatch_usage_alerts(_res.tenant_id, _res.feature_id, _feat.feature_key, _new_used, _agg.included_quantity, _res.period_start);

  return jsonb_build_object(
    'already_committed', false,
    'reservation_id', _res.id,
    'usage_event_id', _evt_id,
    'used_quantity', _new_used,
    'overage_quantity', _new_overage
  );
end $$;
revoke all on function public.commit_tenant_quota(uuid, numeric, text, jsonb, bigint) from public, anon;
grant execute on function public.commit_tenant_quota(uuid, numeric, text, jsonb, bigint) to authenticated, service_role;

create or replace function public.release_tenant_quota(
  p_reservation_id uuid,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _res public.usage_quota_reservations;
begin
  select * into _res from public.usage_quota_reservations where id = p_reservation_id for update;
  if not found then raise exception 'Quota reservation not found' using errcode = 'P0002'; end if;

  if auth.role() <> 'service_role' and not public.is_tenant_member(_res.tenant_id) and not public.is_admin() then
    raise exception 'Unauthorized to release quota reservation' using errcode = '42501';
  end if;

  if _res.status in ('released', 'expired') then
    return jsonb_build_object('released', true, 'already_released', true);
  end if;
  if _res.status = 'committed' then
    raise exception 'Cannot release an already committed reservation' using errcode = '22023';
  end if;

  update public.usage_period_aggregates
  set reserved_quantity = greatest(0, reserved_quantity - _res.requested_quantity), updated_at = now()
  where tenant_id = _res.tenant_id
    and feature_id = _res.feature_id
    and period_start = _res.period_start
    and period_end = _res.period_end;

  update public.usage_quota_reservations
  set status = 'released', updated_at = now()
  where id = _res.id;

  return jsonb_build_object('released', true, 'already_released', false, 'reason', p_reason);
end $$;
revoke all on function public.release_tenant_quota(uuid, text) from public, anon;
grant execute on function public.release_tenant_quota(uuid, text) to authenticated, service_role;

create or replace function public.expire_stale_quota_reservations()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  _r record;
  _count int := 0;
begin
  if auth.role() <> 'service_role' and not public.is_admin() then
    raise exception 'Unauthorized' using errcode = '42501';
  end if;

  for _r in
    select * from public.usage_quota_reservations
    where status = 'reserved' and expires_at <= now()
    for update skip locked
  loop
    update public.usage_period_aggregates
    set reserved_quantity = greatest(0, reserved_quantity - _r.requested_quantity), updated_at = now()
    where tenant_id = _r.tenant_id
      and feature_id = _r.feature_id
      and period_start = _r.period_start
      and period_end = _r.period_end;

    update public.usage_quota_reservations
    set status = 'expired', updated_at = now()
    where id = _r.id;

    _count := _count + 1;
  end loop;
  return _count;
end $$;
revoke all on function public.expire_stale_quota_reservations() from public, anon, authenticated;
grant execute on function public.expire_stale_quota_reservations() to service_role;

-- Direct Idempotent Usage Event Recorder (for shadow metering & post-action metering)
create or replace function public.record_usage_event(
  p_tenant_id uuid,
  p_feature_key text,
  p_quantity numeric,
  p_idempotency_key text,
  p_source_service text default 'backend-rpc',
  p_subject_type text default null,
  p_subject_id text default null,
  p_attributes jsonb default '{}'::jsonb,
  p_cost_minor bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _existing public.tenant_usage_events;
  _feat public.commercial_features;
  _meter public.usage_meters;
  _ent jsonb;
  _p_start timestamptz;
  _p_end timestamptz;
  _included numeric;
  _evt_id uuid;
  _agg public.usage_period_aggregates;
begin
  if auth.role() <> 'service_role' and not public.is_tenant_member(p_tenant_id) and not public.is_admin() then
    raise exception 'Unauthorized: cannot emit usage event for another tenant' using errcode = '42501';
  end if;
  if p_quantity is null or p_quantity < 0 then
    raise exception 'Usage quantity must be non-negative' using errcode = '22023';
  end if;

  select * into _existing from public.tenant_usage_events where idempotency_key = p_idempotency_key;
  if found then
    return jsonb_build_object('duplicate', true, 'event_id', _existing.id, 'quantity', _existing.quantity);
  end if;

  select * into _feat from public.commercial_features where feature_key = trim(p_feature_key);
  if not found then raise exception 'Commercial feature % not found', p_feature_key using errcode = 'P0002'; end if;
  if _feat.meter_id is not null then
    select * into _meter from public.usage_meters where id = _feat.meter_id;
  end if;

  _ent := public.resolve_tenant_entitlement(p_tenant_id, p_feature_key);
  _p_start := coalesce((_ent ->> 'period_start')::timestamptz, date_trunc('month', now()));
  _p_end := coalesce((_ent ->> 'period_end')::timestamptz, date_trunc('month', now()) + interval '1 month');
  _included := coalesce((_ent ->> 'included_quantity')::numeric, 0);

  insert into public.tenant_usage_events (
    event_id, idempotency_key, tenant_id, actor_user_id, subject_type, subject_id,
    feature_id, meter_id, event_name, quantity, unit_key, occurred_at, source_service,
    cost_amount_minor, currency, attributes
  )
  values (
    'evt_' || replace(gen_random_uuid()::text, '-', ''),
    p_idempotency_key,
    p_tenant_id,
    auth.uid(),
    p_subject_type,
    p_subject_id,
    _feat.id,
    _feat.meter_id,
    coalesce(_meter.event_name, _feat.feature_key || '.used'),
    p_quantity,
    coalesce(_feat.unit_key, 'unit'),
    now(),
    coalesce(p_source_service, 'backend-rpc'),
    p_cost_minor,
    case when p_cost_minor is not null then 'INR' else null end,
    coalesce(p_attributes, '{}'::jsonb)
  )
  returning id into _evt_id;

  insert into public.usage_period_aggregates (
    tenant_id, feature_id, meter_id, period_start, period_end, unit_key, used_quantity, included_quantity, overage_quantity
  )
  values (
    p_tenant_id, _feat.id, _feat.meter_id, _p_start, _p_end, coalesce(_feat.unit_key, 'unit'),
    p_quantity, _included, greatest(0, p_quantity - _included)
  )
  on conflict (tenant_id, feature_id, period_start, period_end, unit_key) do update set
    used_quantity = case
      when coalesce(_meter.aggregation, 'sum') = 'max' then greatest(usage_period_aggregates.used_quantity, excluded.used_quantity)
      when coalesce(_meter.aggregation, 'sum') = 'last' then excluded.used_quantity
      else usage_period_aggregates.used_quantity + excluded.used_quantity
    end,
    included_quantity = excluded.included_quantity,
    overage_quantity = greatest(0, (
      case
        when coalesce(_meter.aggregation, 'sum') = 'max' then greatest(usage_period_aggregates.used_quantity, excluded.used_quantity)
        when coalesce(_meter.aggregation, 'sum') = 'last' then excluded.used_quantity
        else usage_period_aggregates.used_quantity + excluded.used_quantity
      end
    ) - excluded.included_quantity),
    updated_at = now()
  returning * into _agg;

  perform public._dispatch_usage_alerts(p_tenant_id, _feat.id, _feat.feature_key, _agg.used_quantity, _agg.included_quantity, _p_start);

  return jsonb_build_object(
    'duplicate', false,
    'event_id', _evt_id,
    'used_quantity', _agg.used_quantity,
    'overage_quantity', _agg.overage_quantity
  );
end $$;
revoke all on function public.record_usage_event(uuid, text, numeric, text, text, text, text, jsonb, bigint) from public, anon;
grant execute on function public.record_usage_event(uuid, text, numeric, text, text, text, text, jsonb, bigint) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 5. Replace Stage 4 check_quota() stub + Instrument promote_job()
--    (Shadow-mode safe until commercial_enforcement_enabled = true)
-- ---------------------------------------------------------------------
create or replace function public.check_quota(p_tenant uuid, p_feature text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _enforce boolean := false;
  _has_commercial_sub boolean := false;
  _fk text := case p_feature
    when 'active_jobs' then 'recruitment.active_jobs'
    when 'seats' then 'tenant.member_seats'
    when 'cir_unlocks' then 'cir.report_unlocks'
    when 'verified_unlocks' then 'candidate.verified_profile_unlocks'
    when 'job_spotlight' then 'recruitment.job_spotlight_days'
    else p_feature
  end;
  _ent jsonb;
  _active_jobs int;
begin
  if p_tenant is null then return true; end if;

  select coalesce((value #>> '{}')::boolean, false) into _enforce
  from public.platform_settings where key = 'commercial_enforcement_enabled';

  select exists (
    select 1 from public.commercial_subscriptions
    where tenant_id = p_tenant and status in ('trialing', 'active', 'past_due', 'grace_period')
  ) into _has_commercial_sub;

  -- Shadow mode: preserve existing workflows until tenant has a commercial subscription or global enforcement is enabled
  if not _enforce and not _has_commercial_sub then
    return true;
  end if;

  _ent := public.resolve_tenant_entitlement(p_tenant, _fk);
  if not coalesce((_ent ->> 'allowed')::boolean, false) then
    return false;
  end if;

  if (_ent ->> 'limit_policy') in ('unlimited', 'soft_limit', 'bill_overage') then
    return true;
  end if;

  if _fk = 'recruitment.active_jobs' then
    select count(*) into _active_jobs
    from public.employer_job_openings
    where tenant_id = p_tenant and deleted_at is null and status in ('active', 'open');
    return _active_jobs < (coalesce((_ent ->> 'hard_limit_quantity')::numeric, (_ent ->> 'included_quantity')::numeric, 0) + coalesce((_ent ->> 'credit_balance')::numeric, 0));
  end if;

  return coalesce((_ent ->> 'remaining_quantity')::numeric, 0) > 0;
end $$;

create or replace function public.promote_job(p_job_id uuid, p_tier text, p_days integer default 14)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _job public.employer_job_openings;
  _tier text := lower(trim(coalesce(p_tier, 'none')));
  _days int := least(greatest(coalesce(p_days, 14), 1), 90);
  _enforce_promo boolean := false;
  _res public.usage_quota_reservations;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  perform public.require_verified_email();

  if _tier not in ('none', 'featured', 'sponsored') then
    raise exception 'Invalid promotion tier: %. Choose featured, sponsored, or none.', p_tier using errcode = '22023';
  end if;

  select * into _job from public.employer_job_openings where id = p_job_id and deleted_at is null;
  if not found then raise exception 'Job not found' using errcode = '22023'; end if;

  if not (public.has_tenant_permission(_job.tenant_id, 'job.edit') or public.has_tenant_permission(_job.tenant_id, 'job.post')) and not public.is_admin() then
    raise exception 'Unauthorized: job.edit permission required' using errcode = '42501';
  end if;

  if _tier <> 'none' and _job.tenant_id is not null and not public.is_admin() then
    select coalesce((value #>> '{}')::boolean, false) into _enforce_promo
    from public.platform_settings where key = 'commercial_enforce_job_promotion';

    if _enforce_promo then
      _res := public.reserve_tenant_quota(
        _job.tenant_id,
        'recruitment.job_spotlight_days',
        _days,
        'promote:' || p_job_id::text || ':' || _tier || ':' || to_char(now(), 'YYYYMMDDHH24MISS'),
        'job',
        p_job_id::text,
        300
      );
      perform public.commit_tenant_quota(
        _res.id,
        _days,
        'promote_evt:' || _res.id::text,
        jsonb_build_object('job_id', p_job_id, 'tier', _tier, 'days', _days)
      );
    else
      -- Shadow metering: record immutable usage event without blocking legacy workflows
      perform public.record_usage_event(
        _job.tenant_id,
        'recruitment.job_spotlight_days',
        _days,
        'shadow_promote:' || p_job_id::text || ':' || _tier || ':' || to_char(now(), 'YYYYMMDDHH24MISSMS'),
        'jobs-service',
        'job',
        p_job_id::text,
        jsonb_build_object('tier', _tier, 'days', _days, 'shadow_mode', true)
      );
    end if;
  end if;

  update public.employer_job_openings set
    is_featured = (_tier in ('featured', 'sponsored')),
    is_sponsored = (_tier = 'sponsored'),
    promotion_tier = case when _tier = 'none' then null else _tier end,
    promoted_until = case when _tier = 'none' then null else now() + make_interval(days => _days) end,
    updated_at = now()
  where id = p_job_id
  returning * into _job;

  perform public.log_audit(_job.tenant_id, 'job.promote', 'employer_job_openings', _job.id::text,
    jsonb_build_object('title', _job.designation, 'tier', _tier, 'days', _days, 'enforced', _enforce_promo));

  return to_jsonb(_job);
end $$;

-- ---------------------------------------------------------------------
-- 6. Tenant Usage & Entitlement Dashboard Summary RPC
-- ---------------------------------------------------------------------
create or replace function public.get_tenant_usage_summary(p_tenant_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _t uuid;
  _sub jsonb;
  _quotas jsonb := '[]'::jsonb;
  _feat record;
  _events jsonb;
begin
  if p_tenant_id is not null and (public.has_platform_permission('platform.usage.read') or public.has_platform_permission('platform.tenant.commercial.read')) then
    _t := p_tenant_id;
  else
    _t := public.resolve_active_tenant(p_tenant_id, 'commercial.usage.view');
  end if;

  select jsonb_build_object(
    'id', s.id,
    'status', s.status,
    'currency', trim(s.currency),
    'billing_interval', s.billing_interval,
    'current_period_start', s.current_period_start,
    'current_period_end', s.current_period_end,
    'cancel_at_period_end', s.cancel_at_period_end,
    'product_key', p.product_key,
    'product_name', p.display_name,
    'version_number', v.version_number,
    'provider', s.provider
  )
  into _sub
  from public.commercial_subscriptions s
  join public.pricing_product_versions v on v.id = s.plan_product_version_id
  join public.pricing_products p on p.id = v.product_id
  where s.tenant_id = _t and s.is_primary = true
  order by s.created_at desc
  limit 1;

  for _feat in
    select feature_key, display_name, module_key, entitlement_type, unit_key
    from public.commercial_features
    where status = 'active' and is_billable = true
    order by module_key, feature_key
  loop
    _quotas := _quotas || jsonb_build_array(
      public.resolve_tenant_entitlement(_t, _feat.feature_key)
      || jsonb_build_object('display_name', _feat.display_name, 'module_key', _feat.module_key)
    );
  end loop;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', e.id,
    'event_name', e.event_name,
    'feature_key', f.feature_key,
    'quantity', e.quantity,
    'unit_key', e.unit_key,
    'occurred_at', e.occurred_at,
    'source_service', e.source_service,
    'event_status', e.event_status
  ) order by e.occurred_at desc), '[]'::jsonb)
  into _events
  from (
    select * from public.tenant_usage_events where tenant_id = _t order by occurred_at desc limit 50
  ) e
  join public.commercial_features f on f.id = e.feature_id;

  return jsonb_build_object(
    'tenant_id', _t,
    'subscription', _sub,
    'quotas', _quotas,
    'recent_events', _events,
    'synced_at', now()
  );
end $$;
revoke all on function public.get_tenant_usage_summary(uuid) from public, anon;
grant execute on function public.get_tenant_usage_summary(uuid) to authenticated, service_role;
