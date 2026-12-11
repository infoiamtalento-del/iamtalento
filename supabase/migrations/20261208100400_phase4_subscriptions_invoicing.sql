-- =====================================================================
-- PHASE 4: Commercial Subscription Lifecycle, Indian GST Invoicing,
--          Gapless FY Numbering, Credit Notes & Durable Webhook Inbox
-- Migration: 20261208100400_phase4_subscriptions_invoicing.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Indian Financial Year Helper & Gapless Sequence Generator
-- ---------------------------------------------------------------------
create or replace function public._current_indian_fy(p_ts timestamptz default now())
returns text
language sql
immutable
set search_path = public
as $$
  select case
    when extract(month from p_ts) >= 4
      then to_char(p_ts, 'YY') || '-' || to_char(p_ts + interval '1 year', 'YY')
    else to_char(p_ts - interval '1 year', 'YY') || '-' || to_char(p_ts, 'YY')
  end
$$;
revoke all on function public._current_indian_fy(timestamptz) from public, anon, authenticated;
grant execute on function public._current_indian_fy(timestamptz) to service_role;

create or replace function public._next_invoice_number(
  p_doc_type text default 'invoice',
  p_ts timestamptz default now()
)
returns table (invoice_number text, financial_year text)
language plpgsql
security definer
set search_path = public
as $$
declare
  _fy text := public._current_indian_fy(p_ts);
  _seq bigint;
  _prefix text := case when p_doc_type = 'credit_note' then 'TCIR-CN' else 'TCIR' end;
begin
  insert into public.invoice_sequences (financial_year, doc_type, last_seq)
  values (_fy, p_doc_type, 0)
  on conflict on constraint invoice_sequences_pkey do nothing;

  update public.invoice_sequences as seq
  set last_seq = seq.last_seq + 1, updated_at = now()
  where seq.financial_year = _fy
    and seq.doc_type = p_doc_type
  returning seq.last_seq into _seq;

  return query select (_prefix || '/' || _fy || '/' || lpad(_seq::text, 6, '0')), _fy;
end $$;
revoke all on function public._next_invoice_number(text, timestamptz) from public, anon, authenticated;
grant execute on function public._next_invoice_number(text, timestamptz) to service_role;

-- ---------------------------------------------------------------------
-- 2. Negotiated Customer Contracts (Enterprise Overrides)
-- ---------------------------------------------------------------------
create or replace function public.admin_create_tenant_contract(
  p_tenant_id uuid,
  p_contract_key text,
  p_name text,
  p_starts_at timestamptz,
  p_ends_at timestamptz default null,
  p_minimum_commitment_minor bigint default null,
  p_reason text default 'Enterprise negotiated contract',
  p_external_ref text default null
)
returns public.tenant_pricing_contracts
language plpgsql
security definer
set search_path = public
as $$
declare _row public.tenant_pricing_contracts;
begin
  if not public.has_platform_permission('platform.subscription.manage') then
    raise exception 'Unauthorized: platform.subscription.manage required' using errcode = '42501';
  end if;

  insert into public.tenant_pricing_contracts (
    tenant_id, contract_key, name, currency, status, starts_at, ends_at,
    minimum_commitment_minor, external_contract_ref, reason, created_by
  )
  values (
    p_tenant_id, trim(p_contract_key), trim(p_name), 'INR', 'draft', p_starts_at, p_ends_at,
    p_minimum_commitment_minor, p_external_ref, trim(p_reason), auth.uid()
  )
  returning * into _row;

  perform public._write_commercial_audit(
    'platform', p_tenant_id, 'contract.created', 'tenant_pricing_contracts', _row.id::text, p_reason, null, to_jsonb(_row)
  );
  return _row;
end $$;
revoke all on function public.admin_create_tenant_contract(uuid, text, text, timestamptz, timestamptz, bigint, text, text) from public, anon;
grant execute on function public.admin_create_tenant_contract(uuid, text, text, timestamptz, timestamptz, bigint, text, text) to authenticated;

create or replace function public.admin_activate_tenant_contract(
  p_contract_id uuid,
  p_approval_id uuid default null
)
returns public.tenant_pricing_contracts
language plpgsql
security definer
set search_path = public
as $$
declare
  _row public.tenant_pricing_contracts;
  _appr public.commercial_approvals;
begin
  if not public.has_platform_permission('platform.pricing.publish') then
    raise exception 'Unauthorized: platform.pricing.publish required' using errcode = '42501';
  end if;

  select * into _row from public.tenant_pricing_contracts where id = p_contract_id for update;
  if not found then raise exception 'Contract not found' using errcode = 'P0002'; end if;

  if p_approval_id is not null then
    select * into _appr from public.commercial_approvals where id = p_approval_id;
    if not found or _appr.status <> 'approved' or _appr.approval_type <> 'contract_activate' or _appr.target_id <> p_contract_id::text then
      raise exception 'Valid approved contract_activate commercial_approvals record required' using errcode = '42501';
    end if;
  end if;

  update public.tenant_pricing_contracts
  set status = 'active', approved_by = coalesce(_appr.decided_by, auth.uid())
  where id = p_contract_id
  returning * into _row;

  perform public._write_commercial_audit(
    'platform', _row.tenant_id, 'contract.activated', 'tenant_pricing_contracts', _row.id::text,
    _row.reason, null, to_jsonb(_row), p_approval_id::text
  );
  return _row;
end $$;
revoke all on function public.admin_activate_tenant_contract(uuid, uuid) from public, anon;
grant execute on function public.admin_activate_tenant_contract(uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 3. Commercial Subscription Lifecycle RPCs
-- ---------------------------------------------------------------------
create or replace function public.create_commercial_subscription(
  p_tenant_id uuid,
  p_product_version_id uuid,
  p_contract_id uuid default null,
  p_trial_days int default 0,
  p_provider text default 'internal',
  p_initial_status text default 'active'
)
returns public.commercial_subscriptions
language plpgsql
security definer
set search_path = public
as $$
declare
  _ver public.pricing_product_versions;
  _prod public.pricing_products;
  _p_start timestamptz := now();
  _p_end timestamptz;
  _t_end timestamptz := null;
  _status text := p_initial_status;
  _sub public.commercial_subscriptions;
  _plan_proj text;
  _is_platform boolean := (auth.role() = 'service_role' or public.has_platform_permission('platform.subscription.manage'));
  _has_paid_charge boolean := false;
  _trial int := coalesce(p_trial_days, 0);
begin
  if not _is_platform and not public.has_tenant_permission(p_tenant_id, 'billing.manage') then
    raise exception 'Unauthorized to create commercial subscription' using errcode = '42501';
  end if;

  select * into _ver from public.pricing_product_versions where id = p_product_version_id;
  if not found then raise exception 'Product version not found' using errcode = 'P0002'; end if;
  if _ver.status <> 'published' then
    raise exception 'Subscriptions can only be pinned to a published product version (current: %)', _ver.status using errcode = '22023';
  end if;
  select * into _prod from public.pricing_products where id = _ver.product_id;

  if not _is_platform then
    -- Self-serve tenant callers can only select public active products without ad-hoc trials or enterprise contracts
    if not _prod.is_public or _prod.status <> 'active' then
      raise exception 'Unauthorized: private or non-public plans require platform provisioning' using errcode = '42501';
    end if;
    if p_contract_id is not null then
      raise exception 'Unauthorized: negotiated contracts can only be linked by platform staff' using errcode = '42501';
    end if;
    if _trial > 0 then
      raise exception 'Unauthorized: custom trial periods can only be granted by platform staff' using errcode = '42501';
    end if;
    -- Paid offerings must remain pending until payment reconciliation activates them
    select exists (
      select 1 from public.pricing_rate_cards rc
      where rc.product_version_id = p_product_version_id
        and (rc.price_amount_minor > 0 or rc.setup_fee_minor > 0 or coalesce(rc.package_price_minor, 0) > 0)
    ) into _has_paid_charge;
    _status := case when _has_paid_charge then 'pending' else 'active' end;
  elsif p_contract_id is not null then
    if not exists (
      select 1 from public.tenant_pricing_contracts
      where id = p_contract_id and tenant_id = p_tenant_id and status = 'active'
    ) then
      raise exception 'Contract must belong to tenant and be active before attaching to subscription' using errcode = '22023';
    end if;
  end if;

  if _trial > 0 then
    _status := 'trialing';
    _t_end := _p_start + make_interval(days => _trial);
    _p_end := _t_end;
  else
    _p_end := case _ver.billing_interval
      when 'day' then _p_start + make_interval(days => _ver.interval_count)
      when 'week' then _p_start + make_interval(weeks => _ver.interval_count)
      when 'year' then _p_start + make_interval(years => _ver.interval_count)
      else _p_start + make_interval(months => _ver.interval_count)
    end;
  end if;

  insert into public.commercial_subscriptions (
    tenant_id, plan_product_version_id, contract_id, status, currency,
    billing_interval, interval_count, current_period_start, current_period_end,
    trial_start, trial_end, provider, is_primary
  )
  values (
    p_tenant_id, p_product_version_id, p_contract_id, _status, _ver.currency,
    case when _ver.billing_interval = 'one_time' then 'month' else _ver.billing_interval end,
    _ver.interval_count, _p_start, _p_end,
    case when _t_end is not null then _p_start else null end,
    _t_end, coalesce(p_provider, 'internal'), true
  )
  returning * into _sub;

  -- Project canonical plan string onto tenant_organizations only once active/trialing
  if _sub.status in ('active', 'trialing') then
    _plan_proj := case
      when _prod.product_key ilike '%enterprise%' then 'enterprise'
      when _prod.product_key ilike '%growth%' or _prod.product_key ilike '%cpvpv%' then 'growth'
      else 'free'
    end;
    update public.tenant_organizations set plan = _plan_proj, updated_at = now() where id = p_tenant_id;
  end if;

  insert into public.commercial_outbox_events (aggregate_type, aggregate_id, event_type, payload, idempotency_key)
  values (
    'commercial_subscription', _sub.id::text, 'subscription.created',
    jsonb_build_object('tenant_id', p_tenant_id, 'subscription_id', _sub.id, 'product_version_id', p_product_version_id, 'status', _sub.status),
    'sub:created:' || _sub.id::text
  )
  on conflict (idempotency_key) do nothing;

  perform public._write_commercial_audit(
    case when public.has_platform_permission('platform.subscription.manage') then 'platform' else 'tenant' end,
    p_tenant_id, 'subscription.created', 'commercial_subscriptions', _sub.id::text,
    'Subscribed to ' || _prod.display_name || ' v' || _ver.version_number,
    null, to_jsonb(_sub)
  );

  return _sub;
end $$;
revoke all on function public.create_commercial_subscription(uuid, uuid, uuid, int, text, text) from public, anon;
grant execute on function public.create_commercial_subscription(uuid, uuid, uuid, int, text, text) to authenticated, service_role;

create or replace function public.attach_subscription_item(
  p_subscription_id uuid,
  p_product_version_id uuid,
  p_rate_card_id uuid,
  p_quantity numeric default 1
)
returns public.commercial_subscription_items
language plpgsql
security definer
set search_path = public
as $$
declare
  _sub public.commercial_subscriptions;
  _ver public.pricing_product_versions;
  _prod public.pricing_products;
  _rc public.pricing_rate_cards;
  _feat public.commercial_features;
  _item public.commercial_subscription_items;
begin
  select * into _sub from public.commercial_subscriptions where id = p_subscription_id;
  if not found then raise exception 'Subscription not found' using errcode = 'P0002'; end if;

  -- Direct active add-on / credit-pack attachment is strictly platform/webhook-fulfillment only
  -- so tenant callers cannot self-mint unpaid credits via direct RPC invocation.
  if auth.role() <> 'service_role'
     and not public.has_platform_permission('platform.subscription.manage') then
    raise exception 'Unauthorized: paid add-ons and credit packs must be fulfilled via payment or platform staff' using errcode = '42501';
  end if;

  select * into _ver from public.pricing_product_versions where id = p_product_version_id and status = 'published';
  if not found then raise exception 'Add-on version must be published' using errcode = '22023'; end if;
  select * into _prod from public.pricing_products where id = _ver.product_id;
  select * into _rc from public.pricing_rate_cards where id = p_rate_card_id and product_version_id = p_product_version_id;
  if not found then raise exception 'Rate card does not belong to specified product version' using errcode = '22023'; end if;

  insert into public.commercial_subscription_items (
    subscription_id, product_version_id, rate_card_id, quantity, status
  )
  values (p_subscription_id, p_product_version_id, p_rate_card_id, p_quantity, 'active')
  returning * into _item;

  -- If credit_pack product with an attached feature & included/package quantity, grant credits automatically
  if _prod.product_type = 'credit_pack' and _rc.feature_id is not null then
    select * into _feat from public.commercial_features where id = _rc.feature_id;
    if found then
      perform public.admin_grant_usage_credits(
        _sub.tenant_id,
        _feat.feature_key,
        greatest(coalesce(_rc.package_size, _rc.included_quantity, 1), 1) * p_quantity,
        'Credit pack attached: ' || _prod.display_name,
        'subscription_item',
        _item.id::text,
        now() + interval '1 year',
        'sub_item_credit:' || _item.id::text
      );
    end if;
  end if;

  perform public._write_commercial_audit(
    case when public.has_platform_permission('platform.subscription.manage') then 'platform' else 'tenant' end,
    _sub.tenant_id, 'subscription.item_attached', 'commercial_subscription_items', _item.id::text,
    _prod.display_name, null, to_jsonb(_item)
  );
  return _item;
end $$;
revoke all on function public.attach_subscription_item(uuid, uuid, uuid, numeric) from public, anon;
grant execute on function public.attach_subscription_item(uuid, uuid, uuid, numeric) to authenticated, service_role;

-- State Machine Transition + Non-Destructive Downgrade (pauses excess active jobs)
create or replace function public.transition_subscription_status(
  p_subscription_id uuid,
  p_new_status text,
  p_reason text default null,
  p_free_job_cap int default 2
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _sub public.commercial_subscriptions;
  _before jsonb;
  _paused_jobs int := 0;
  _is_platform boolean := (auth.role() = 'service_role' or public.has_platform_permission('platform.subscription.manage'));
  _free_cap int := greatest(0, coalesce(p_free_job_cap, 2));
begin
  select * into _sub from public.commercial_subscriptions where id = p_subscription_id for update;
  if not found then raise exception 'Subscription not found' using errcode = 'P0002'; end if;

  if not _is_platform then
    if not public.has_tenant_permission(_sub.tenant_id, 'billing.manage') then
      raise exception 'Unauthorized to modify subscription status' using errcode = '42501';
    end if;
    if p_new_status not in ('cancel_at_period_end', 'cancelled') then
      raise exception 'Unauthorized: tenant billing managers may only request cancellation' using errcode = '42501';
    end if;
    if _sub.status in ('cancelled', 'expired', 'suspended') then
      raise exception 'Subscription in status % cannot be transitioned by tenant user', _sub.status using errcode = '22023';
    end if;
    _free_cap := 2;
  end if;

  _before := to_jsonb(_sub);

  update public.commercial_subscriptions
  set
    status = p_new_status,
    cancel_at_period_end = case when p_new_status = 'cancel_at_period_end' then true else cancel_at_period_end end,
    cancelled_at = case when p_new_status = 'cancelled' then coalesce(cancelled_at, now()) else cancelled_at end,
    suspended_at = case when p_new_status = 'suspended' then coalesce(suspended_at, now()) else suspended_at end,
    updated_at = now()
  where id = p_subscription_id
  returning * into _sub;

  -- On cancel/expire/suspend: downgrade tenant projection to 'free' and PAUSE (never delete) excess active jobs
  if p_new_status in ('cancelled', 'expired', 'suspended') then
    update public.tenant_organizations set plan = 'free', updated_at = now() where id = _sub.tenant_id;

    with ranked_jobs as (
      select id, row_number() over (order by created_at desc) as rn
      from public.employer_job_openings
      where tenant_id = _sub.tenant_id and deleted_at is null and status in ('active', 'open')
    )
    update public.employer_job_openings j
    set status = 'paused', updated_at = now()
    from ranked_jobs r
    where j.id = r.id and r.rn > _free_cap;

    get diagnostics _paused_jobs = row_count;
  end if;

  perform public._write_commercial_audit(
    case when auth.role() = 'service_role' then 'system'
         when public.has_platform_permission('platform.subscription.manage') then 'platform'
         else 'tenant' end,
    _sub.tenant_id, 'subscription.status_changed', 'commercial_subscriptions', _sub.id::text,
    p_reason, _before, to_jsonb(_sub) || jsonb_build_object('paused_excess_jobs', _paused_jobs)
  );

  return jsonb_build_object(
    'subscription_id', _sub.id,
    'status', _sub.status,
    'paused_excess_jobs', _paused_jobs
  );
end $$;
revoke all on function public.transition_subscription_status(uuid, text, text, int) from public, anon;
grant execute on function public.transition_subscription_status(uuid, text, text, int) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 4. Commercial Rating, Draft Invoice Preview & Finalization (Indian GST)
-- ---------------------------------------------------------------------
create or replace function public.generate_commercial_invoice_preview(
  p_tenant_id uuid,
  p_subscription_id uuid default null,
  p_period_start timestamptz default null,
  p_period_end timestamptz default null,
  p_discount_minor bigint default 0
)
returns public.commercial_invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  _tenant public.tenant_organizations;
  _emp public.employers;
  _sub public.commercial_subscriptions;
  _ver public.pricing_product_versions;
  _prod public.pricing_products;
  _p_start timestamptz;
  _p_end timestamptz;
  _fy text;
  _draft_num text;
  _inv public.commercial_invoices;
  _rc record;
  _si record;
  _qty numeric;
  _overage_qty numeric;
  _cost_minor bigint;
  _line_minor bigint;
  _agg_id uuid;
  _subtotal bigint := 0;
  _disc bigint := greatest(0, coalesce(p_discount_minor, 0));
  _taxable bigint;
  _gst_rate numeric;
  _seller_state text;
  _buyer_state text;
  _buyer_gstin text;
  _tax_minor bigint;
  _cgst bigint := 0;
  _sgst bigint := 0;
  _igst bigint := 0;
  _seats int;
begin
  if auth.role() <> 'service_role'
     and not public.has_platform_permission('platform.subscription.manage')
     and not public.has_tenant_permission(p_tenant_id, 'billing.view') then
    raise exception 'Unauthorized to generate invoice preview' using errcode = '42501';
  end if;

  select * into _tenant from public.tenant_organizations where id = p_tenant_id;
  if not found then raise exception 'Tenant organization not found' using errcode = 'P0002'; end if;
  select * into _emp from public.employers where tenant_id = p_tenant_id limit 1;

  if p_subscription_id is not null then
    select * into _sub from public.commercial_subscriptions where id = p_subscription_id and tenant_id = p_tenant_id;
  else
    select * into _sub from public.commercial_subscriptions
    where tenant_id = p_tenant_id and is_primary = true
    order by created_at desc limit 1;
  end if;
  if _sub.id is null then raise exception 'No commercial subscription found for tenant' using errcode = 'P0002'; end if;

  select * into _ver from public.pricing_product_versions where id = _sub.plan_product_version_id;
  select * into _prod from public.pricing_products where id = _ver.product_id;

  _p_start := coalesce(p_period_start, _sub.current_period_start, date_trunc('month', now()));
  _p_end := coalesce(p_period_end, _sub.current_period_end, _p_start + interval '1 month');
  _fy := public._current_indian_fy(_p_start);
  _draft_num := 'DRAFT-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));

  select coalesce((value #>> '{}')::numeric, 18) into _gst_rate from public.platform_settings where key = 'gst_rate';
  select coalesce(value #>> '{}', 'Karnataka') into _seller_state from public.platform_settings where key = 'seller_state';
  _buyer_state := coalesce(_tenant.billing_state, _emp.hq_city, 'Karnataka');
  _buyer_gstin := coalesce(_tenant.gstin, _emp.gst_number);

  insert into public.commercial_invoices (
    tenant_id, subscription_id, invoice_number, financial_year, currency,
    period_start, period_end, status, gst_rate, buyer_state, buyer_gstin,
    seller_snapshot, buyer_snapshot, billing_snapshot
  )
  values (
    p_tenant_id, _sub.id, _draft_num, _fy, _sub.currency,
    _p_start, _p_end, 'draft', _gst_rate, _buyer_state, _buyer_gstin,
    jsonb_build_object('legal_name', 'IAM Talento / TalentCIR Technologies Pvt Ltd', 'state', _seller_state, 'sac_code', _ver.sac_code),
    jsonb_build_object('tenant_id', _tenant.id, 'company_name', coalesce(_emp.company_name, _tenant.name), 'gstin', _buyer_gstin, 'state', _buyer_state, 'email', _emp.official_email),
    jsonb_build_object('product_key', _prod.product_key, 'product_name', _prod.display_name, 'version_id', _ver.id, 'version_number', _ver.version_number)
  )
  returning * into _inv;

  select count(*) into _seats
  from public.tenant_memberships
  where tenant_id = p_tenant_id and status = 'active' and billable_seat = true;
  _seats := greatest(1, _seats);

  -- Rate every base plan rate card
  for _rc in
    select rc.*, f.feature_key
    from public.pricing_rate_cards rc
    left join public.commercial_features f on f.id = rc.feature_id
    where rc.product_version_id = _ver.id
    order by rc.sort_order, rc.created_at
  loop
    _agg_id := null;
    _cost_minor := 0;
    _overage_qty := 0;

    if _rc.pricing_model = 'one_time' or (_rc.pricing_model = 'flat' and (not _rc.overage_enabled or _rc.feature_id is null)) then
      _qty := 1;
    elsif _rc.pricing_model = 'per_seat' then
      _qty := _seats;
    else
      select id, used_quantity, overage_quantity into _agg_id, _qty, _overage_qty
      from public.usage_period_aggregates
      where tenant_id = p_tenant_id
        and feature_id = _rc.feature_id
        and period_start >= _p_start and period_end <= _p_end
      order by updated_at desc
      limit 1;
      _qty := coalesce(_qty, 0);
      _overage_qty := coalesce(_overage_qty, 0);

      -- Exclude units already paid via prepaid usage credits so tenants are never double-billed
      if _qty > _rc.included_quantity then
        _qty := _rc.included_quantity + _overage_qty;
      end if;

      if _rc.pricing_model = 'cost_plus' then
        select coalesce(sum(cost_amount_minor), 0) into _cost_minor
        from public.tenant_usage_events
        where tenant_id = p_tenant_id and feature_id = _rc.feature_id
          and occurred_at >= _p_start and occurred_at < _p_end;
      end if;
    end if;

    _line_minor := public._rate_quantity_minor(_rc.id, _qty, _cost_minor);
    _subtotal := _subtotal + _line_minor;

    insert into public.commercial_invoice_lines (
      invoice_id, product_key, product_name_snapshot, feature_key, rate_card_id,
      line_type, description, period_start, period_end, quantity, unit_key,
      unit_amount_minor, subtotal_minor, tax_rate, total_minor,
      source_usage_period_id, price_snapshot
    )
    values (
      _inv.id,
      _prod.product_key,
      _prod.display_name || ' v' || _ver.version_number,
      _rc.feature_key,
      _rc.id,
      case
        when _rc.pricing_model = 'flat' then 'recurring'
        when _rc.pricing_model = 'per_seat' then 'seat'
        when _rc.pricing_model = 'one_time' then 'one_time'
        else 'usage'
      end,
      _rc.invoice_label,
      _p_start, _p_end,
      _qty,
      _rc.unit_key,
      coalesce(_rc.overage_unit_amount_minor, _rc.price_amount_minor),
      _line_minor,
      _gst_rate,
      _line_minor,
      _agg_id,
      jsonb_build_object(
        'pricing_model', _rc.pricing_model,
        'price_amount_minor', _rc.price_amount_minor,
        'included_quantity', _rc.included_quantity,
        'overage_unit_amount_minor', _rc.overage_unit_amount_minor,
        'package_size', _rc.package_size,
        'package_price_minor', _rc.package_price_minor
      )
    );
  end loop;

  -- Rate active subscription add-on items
  for _si in
    select si.*, rc.invoice_label, rc.pricing_model, rc.price_amount_minor, rc.unit_key, p.product_key, p.display_name, v.version_number, f.feature_key
    from public.commercial_subscription_items si
    join public.pricing_rate_cards rc on rc.id = si.rate_card_id
    join public.pricing_product_versions v on v.id = si.product_version_id
    join public.pricing_products p on p.id = v.product_id
    left join public.commercial_features f on f.id = rc.feature_id
    where si.subscription_id = _sub.id and si.status = 'active'
  loop
    _line_minor := public._rate_quantity_minor(_si.rate_card_id, _si.quantity, 0);
    _subtotal := _subtotal + _line_minor;

    insert into public.commercial_invoice_lines (
      invoice_id, product_key, product_name_snapshot, feature_key, rate_card_id,
      line_type, description, period_start, period_end, quantity, unit_key,
      unit_amount_minor, subtotal_minor, tax_rate, total_minor,
      source_reference, price_snapshot
    )
    values (
      _inv.id, _si.product_key, _si.display_name || ' v' || _si.version_number, _si.feature_key, _si.rate_card_id,
      'addon', _si.invoice_label, _p_start, _p_end, _si.quantity, _si.unit_key,
      _si.price_amount_minor, _line_minor, _gst_rate, _line_minor,
      jsonb_build_object('subscription_item_id', _si.id),
      jsonb_build_object('pricing_model', _si.pricing_model, 'price_amount_minor', _si.price_amount_minor)
    );
  end loop;

  _disc := least(_disc, _subtotal);
  _taxable := _subtotal - _disc;
  _tax_minor := round(_taxable::numeric * _gst_rate / 100.0)::bigint;

  if lower(trim(coalesce(_buyer_state, ''))) = lower(trim(_seller_state)) then
    _cgst := _tax_minor / 2;
    _sgst := _tax_minor - _cgst;
  else
    _igst := _tax_minor;
  end if;

  update public.commercial_invoices
  set
    subtotal_minor = _subtotal,
    discount_minor = _disc,
    taxable_minor = _taxable,
    cgst_minor = _cgst,
    sgst_minor = _sgst,
    igst_minor = _igst,
    tax_minor = _tax_minor,
    total_minor = _taxable + _tax_minor,
    amount_due_minor = _taxable + _tax_minor
  where id = _inv.id
  returning * into _inv;

  return _inv;
end $$;
revoke all on function public.generate_commercial_invoice_preview(uuid, uuid, timestamptz, timestamptz, bigint) from public, anon;
grant execute on function public.generate_commercial_invoice_preview(uuid, uuid, timestamptz, timestamptz, bigint) to authenticated, service_role;

-- Finalize Draft Invoice (Mints gapless Indian FY number & freezes immutable lines)
create or replace function public.finalize_commercial_invoice(
  p_invoice_id uuid,
  p_due_days int default 15
)
returns public.commercial_invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  _inv public.commercial_invoices;
  _seq record;
begin
  select * into _inv from public.commercial_invoices where id = p_invoice_id for update;
  if not found then raise exception 'Invoice not found' using errcode = 'P0002'; end if;

  if auth.role() <> 'service_role'
     and not public.has_platform_permission('platform.subscription.manage')
     and not public.has_platform_permission('platform.billing.adjust') then
    raise exception 'Unauthorized to finalize commercial invoice' using errcode = '42501';
  end if;

  if _inv.status <> 'draft' then
    return _inv;
  end if;

  select * into _seq from public._next_invoice_number('invoice', now());

  update public.commercial_invoices
  set
    invoice_number = _seq.invoice_number,
    financial_year = _seq.financial_year,
    status = case when total_minor = 0 then 'paid' else 'open' end,
    amount_due_minor = case when total_minor = 0 then 0 else total_minor end,
    finalized_at = now(),
    due_at = now() + make_interval(days => greatest(0, coalesce(p_due_days, 15)))
  where id = p_invoice_id
  returning * into _inv;

  insert into public.commercial_outbox_events (aggregate_type, aggregate_id, event_type, payload, idempotency_key)
  values (
    'commercial_invoice', _inv.id::text, 'invoice.finalized',
    jsonb_build_object('invoice_id', _inv.id, 'invoice_number', _inv.invoice_number, 'tenant_id', _inv.tenant_id, 'total_minor', _inv.total_minor),
    'inv:finalized:' || _inv.id::text
  )
  on conflict (idempotency_key) do nothing;

  perform public._write_commercial_audit(
    case when auth.role() = 'service_role' then 'system' else 'platform' end,
    _inv.tenant_id, 'invoice.finalized', 'commercial_invoices', _inv.id::text,
    'Finalized GST invoice ' || _inv.invoice_number, null, to_jsonb(_inv)
  );

  return _inv;
end $$;
revoke all on function public.finalize_commercial_invoice(uuid, int) from public, anon;
grant execute on function public.finalize_commercial_invoice(uuid, int) to authenticated, service_role;

-- Create Payment Order linked to an Open Commercial Invoice (Rupees <-> Paise Bridge)
create or replace function public.create_commercial_checkout_order(
  p_invoice_id uuid,
  p_gateway text default 'razorpay',
  p_idempotency_key text default null
)
returns public.payment_orders
language plpgsql
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _inv public.commercial_invoices;
  _order public.payment_orders;
  _key text;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  if p_gateway not in ('razorpay', 'stripe', 'wallet') then
    raise exception 'Unsupported payment gateway %', p_gateway using errcode = '22023';
  end if;

  select * into _inv from public.commercial_invoices where id = p_invoice_id;
  if not found then raise exception 'Invoice not found' using errcode = 'P0002'; end if;

  if not public.has_tenant_permission(_inv.tenant_id, 'billing.manage')
     and not public.has_platform_permission('platform.billing.adjust') then
    raise exception 'Unauthorized: billing.manage required' using errcode = '42501';
  end if;
  if _inv.status not in ('open', 'past_due') or _inv.amount_due_minor <= 0 then
    raise exception 'Invoice % is not payable (status: %)', _inv.invoice_number, _inv.status using errcode = '22023';
  end if;

  _key := _inv.tenant_id::text || ':inv:' || _inv.id::text || ':' || coalesce(nullif(trim(p_idempotency_key), ''), 'primary');
  select * into _order from public.payment_orders where idempotency_key = _key;
  if found then return _order; end if;

  insert into public.payment_orders (
    user_id, tenant_id, item_type, item_id, item_ref, currency,
    base_amount, discount_amount, taxable_amount, gst_rate, cgst, sgst, igst, total_amount,
    buyer_state, buyer_gstin, gateway, idempotency_key, status, metadata
  )
  values (
    _uid, _inv.tenant_id, 'subscription', _inv.id, 'Invoice ' || _inv.invoice_number, trim(_inv.currency),
    round(_inv.subtotal_minor / 100.0, 2),
    round(_inv.discount_minor / 100.0, 2),
    round(_inv.taxable_minor / 100.0, 2),
    _inv.gst_rate,
    round(_inv.cgst_minor / 100.0, 2),
    round(_inv.sgst_minor / 100.0, 2),
    round(_inv.igst_minor / 100.0, 2),
    round(_inv.amount_due_minor / 100.0, 2),
    _inv.buyer_state,
    _inv.buyer_gstin,
    p_gateway,
    _key,
    'created',
    jsonb_build_object('commercial_invoice_id', _inv.id, 'invoice_number', _inv.invoice_number)
  )
  returning * into _order;

  return _order;
end $$;
revoke all on function public.create_commercial_checkout_order(uuid, text, text) from public, anon;
grant execute on function public.create_commercial_checkout_order(uuid, text, text) to authenticated;

-- Reconcile Payment Order -> Commercial Invoice (Idempotent)
create or replace function public.apply_payment_order_to_invoice(
  p_invoice_id uuid,
  p_payment_order_id uuid
)
returns public.commercial_invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  _inv public.commercial_invoices;
  _ord public.payment_orders;
  _paid_minor bigint;
  _total_applied bigint;
begin
  if auth.role() <> 'service_role' and not public.has_platform_permission('platform.billing.adjust') then
    raise exception 'Unauthorized to reconcile invoice payment' using errcode = '42501';
  end if;

  select * into _inv from public.commercial_invoices where id = p_invoice_id for update;
  if not found then raise exception 'Invoice not found' using errcode = 'P0002'; end if;

  select * into _ord from public.payment_orders where id = p_payment_order_id;
  if not found then raise exception 'Payment order not found' using errcode = 'P0002'; end if;
  if _ord.tenant_id is distinct from _inv.tenant_id then
    raise exception 'Payment order does not belong to invoice tenant' using errcode = '42501';
  end if;
  if _ord.status not in ('captured', 'entitled') then
    raise exception 'Payment order is not captured/entitled (status: %)', _ord.status using errcode = '22023';
  end if;

  _paid_minor := round(_ord.total_amount * 100.0)::bigint;

  insert into public.commercial_invoice_payments (invoice_id, payment_order_id, applied_amount_minor)
  values (p_invoice_id, p_payment_order_id, _paid_minor)
  on conflict (invoice_id, payment_order_id) do nothing;

  select coalesce(sum(applied_amount_minor), 0) into _total_applied
  from public.commercial_invoice_payments where invoice_id = p_invoice_id;

  update public.commercial_invoices
  set
    amount_paid_minor = _total_applied,
    amount_due_minor = greatest(0, total_minor - _total_applied),
    status = case when _total_applied >= total_minor then 'paid' else status end
  where id = p_invoice_id
  returning * into _inv;

  if _inv.status = 'paid' and _inv.subscription_id is not null then
    update public.commercial_subscriptions
    set status = 'active', updated_at = now()
    where id = _inv.subscription_id and status in ('pending', 'past_due', 'grace_period');

    update public.tenant_organizations t
    set plan = case
      when p.product_key ilike '%enterprise%' then 'enterprise'
      when p.product_key ilike '%growth%' or p.product_key ilike '%cpvpv%' then 'growth'
      else t.plan
    end,
    updated_at = now()
    from public.commercial_subscriptions s
    join public.pricing_product_versions v on v.id = s.plan_product_version_id
    join public.pricing_products p on p.id = v.product_id
    where s.id = _inv.subscription_id and t.id = _inv.tenant_id;
  end if;

  perform public._write_commercial_audit(
    case when auth.role() = 'service_role' then 'provider' else 'platform' end,
    _inv.tenant_id, 'invoice.payment_applied', 'commercial_invoices', _inv.id::text,
    'Payment order ' || p_payment_order_id::text, null, to_jsonb(_inv)
  );

  return _inv;
end $$;
revoke all on function public.apply_payment_order_to_invoice(uuid, uuid) from public, anon;
grant execute on function public.apply_payment_order_to_invoice(uuid, uuid) to authenticated, service_role;

-- Issue Immutable Credit Note / Billing Adjustment (never edits finalized invoice lines)
create or replace function public.issue_commercial_credit_note(
  p_invoice_id uuid,
  p_amount_minor bigint,
  p_reason text,
  p_approval_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _orig public.commercial_invoices;
  _appr public.commercial_approvals;
  _seq record;
  _cn public.commercial_invoices;
  _adj public.billing_adjustments;
  _already_credited bigint := 0;
  _cn_taxable bigint := 0;
  _cn_tax bigint := 0;
  _cn_cgst bigint := 0;
  _cn_sgst bigint := 0;
  _cn_igst bigint := 0;
begin
  if auth.role() <> 'service_role' and not public.has_platform_permission('platform.billing.adjust') then
    raise exception 'Unauthorized: platform.billing.adjust required' using errcode = '42501';
  end if;
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'Credit note amount must be positive' using errcode = '22023';
  end if;
  if length(trim(coalesce(p_reason, ''))) < 3 then
    raise exception 'Reason is required for credit notes' using errcode = '22023';
  end if;

  select * into _orig from public.commercial_invoices where id = p_invoice_id for update;
  if not found or _orig.status in ('draft', 'void') then
    raise exception 'Credit notes can only be issued against finalized non-void invoices' using errcode = '22023';
  end if;
  if _orig.credit_note_for_invoice_id is not null then
    raise exception 'Cannot issue a credit note against another credit note' using errcode = '22023';
  end if;

  select coalesce(sum(abs(total_minor)), 0) into _already_credited
  from public.commercial_invoices
  where credit_note_for_invoice_id = _orig.id;

  if (_already_credited + p_amount_minor) > _orig.total_minor then
    raise exception 'Cumulative credit notes (% + %) exceed original invoice total (%)',
      _already_credited, p_amount_minor, _orig.total_minor using errcode = '22023';
  end if;

  if p_approval_id is not null then
    select * into _appr from public.commercial_approvals where id = p_approval_id;
    if not found or _appr.status <> 'approved' then
      raise exception 'Valid approved approval record required' using errcode = '42501';
    end if;
  end if;

  -- Proportional Indian GST reversal matching original invoice's GST rate and intra/inter-state split
  if _orig.gst_rate > 0 and _orig.tax_minor > 0 then
    _cn_taxable := round(p_amount_minor::numeric * 100.0 / (100.0 + _orig.gst_rate))::bigint;
    _cn_tax := p_amount_minor - _cn_taxable;
    if _orig.igst_minor > 0 then
      _cn_igst := _cn_tax;
    else
      _cn_cgst := _cn_tax / 2;
      _cn_sgst := _cn_tax - _cn_cgst;
    end if;
  else
    _cn_taxable := p_amount_minor;
  end if;

  select * into _seq from public._next_invoice_number('credit_note', now());

  insert into public.commercial_invoices (
    tenant_id, subscription_id, invoice_number, financial_year, currency,
    status, subtotal_minor, taxable_minor, gst_rate, cgst_minor, sgst_minor, igst_minor, tax_minor, total_minor,
    amount_paid_minor, amount_due_minor, buyer_state, buyer_gstin,
    seller_snapshot, buyer_snapshot, billing_snapshot, credit_note_for_invoice_id, finalized_at
  )
  values (
    _orig.tenant_id, _orig.subscription_id, _seq.invoice_number, _seq.financial_year, _orig.currency,
    'refunded', -_cn_taxable, -_cn_taxable, _orig.gst_rate, -_cn_cgst, -_cn_sgst, -_cn_igst, -_cn_tax, -p_amount_minor,
    0, 0, _orig.buyer_state, _orig.buyer_gstin,
    _orig.seller_snapshot, _orig.buyer_snapshot,
    jsonb_build_object('reason', trim(p_reason), 'original_invoice', _orig.invoice_number),
    _orig.id, now()
  )
  returning * into _cn;

  insert into public.billing_adjustments (
    tenant_id, invoice_id, adjustment_type, amount_minor, currency, reason, created_by, approved_by
  )
  values (
    _orig.tenant_id, _orig.id, 'credit', p_amount_minor, _orig.currency, trim(p_reason), auth.uid(), coalesce(_appr.decided_by, auth.uid())
  )
  returning * into _adj;

  perform public._write_commercial_audit(
    case when auth.role() = 'service_role' then 'system' else 'platform' end,
    _orig.tenant_id, 'invoice.credit_note_issued', 'commercial_invoices', _cn.id::text,
    p_reason, to_jsonb(_orig), to_jsonb(_cn), p_approval_id::text
  );

  return jsonb_build_object('credit_note', to_jsonb(_cn), 'adjustment', to_jsonb(_adj));
end $$;
revoke all on function public.issue_commercial_credit_note(uuid, bigint, text, uuid) from public, anon;
grant execute on function public.issue_commercial_credit_note(uuid, bigint, text, uuid) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 5. Durable Idempotent Webhook Inbox RPCs (for PaymentProviderAdapter)
-- ---------------------------------------------------------------------
create or replace function public.ingest_billing_webhook(
  p_provider text,
  p_provider_event_id text,
  p_event_type text,
  p_payload jsonb,
  p_signature_verified boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _existing public.billing_webhook_inbox;
  _row public.billing_webhook_inbox;
begin
  if auth.role() <> 'service_role' and not public.has_platform_permission('platform.billing.adjust') then
    raise exception 'Unauthorized webhook ingestion' using errcode = '42501';
  end if;

  select * into _existing
  from public.billing_webhook_inbox
  where provider = p_provider and provider_event_id = p_provider_event_id;

  if found then
    return jsonb_build_object('duplicate', true, 'inbox_id', _existing.id, 'status', _existing.status);
  end if;

  insert into public.billing_webhook_inbox (
    provider, provider_event_id, event_type, payload, signature_verified, status
  )
  values (
    p_provider, p_provider_event_id, p_event_type, coalesce(p_payload, '{}'::jsonb), coalesce(p_signature_verified, false),
    case when coalesce(p_signature_verified, false) then 'received' else 'ignored' end
  )
  returning * into _row;

  return jsonb_build_object('duplicate', false, 'inbox_id', _row.id, 'status', _row.status);
end $$;
revoke all on function public.ingest_billing_webhook(text, text, text, jsonb, boolean) from public, anon;
grant execute on function public.ingest_billing_webhook(text, text, text, jsonb, boolean) to authenticated, service_role;

create or replace function public.mark_billing_webhook_status(
  p_inbox_id uuid,
  p_status text,
  p_error text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.role() <> 'service_role' and not public.has_platform_permission('platform.billing.adjust') then
    raise exception 'Unauthorized' using errcode = '42501';
  end if;

  update public.billing_webhook_inbox
  set
    status = p_status,
    processed_at = case when p_status in ('processed', 'failed', 'ignored') then now() else processed_at end,
    error_message = p_error
  where id = p_inbox_id;
end $$;
revoke all on function public.mark_billing_webhook_status(uuid, text, text) from public, anon;
grant execute on function public.mark_billing_webhook_status(uuid, text, text) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 6. Tenant Commercial Overview RPC (for Employer Workspace + Super Admin)
-- ---------------------------------------------------------------------
create or replace function public.get_tenant_commercial_overview(p_tenant_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _t uuid;
  _usage jsonb;
  _invoices jsonb;
  _wallet jsonb;
  _billing_profile jsonb;
begin
  if p_tenant_id is not null and public.has_platform_permission('platform.tenant.commercial.read') then
    _t := p_tenant_id;
  else
    _t := public.resolve_active_tenant(p_tenant_id, 'billing.view');
  end if;

  _usage := public.get_tenant_usage_summary(_t);

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id,
    'invoice_number', i.invoice_number,
    'financial_year', i.financial_year,
    'status', i.status,
    'currency', trim(i.currency),
    'subtotal_minor', i.subtotal_minor,
    'discount_minor', i.discount_minor,
    'taxable_minor', i.taxable_minor,
    'gst_rate', i.gst_rate,
    'cgst_minor', i.cgst_minor,
    'sgst_minor', i.sgst_minor,
    'igst_minor', i.igst_minor,
    'tax_minor', i.tax_minor,
    'total_minor', i.total_minor,
    'amount_paid_minor', i.amount_paid_minor,
    'amount_due_minor', i.amount_due_minor,
    'period_start', i.period_start,
    'period_end', i.period_end,
    'finalized_at', i.finalized_at,
    'due_at', i.due_at,
    'pdf_path', i.pdf_path,
    'lines', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', l.id,
        'description', l.description,
        'line_type', l.line_type,
        'quantity', l.quantity,
        'unit_key', l.unit_key,
        'unit_amount_minor', l.unit_amount_minor,
        'subtotal_minor', l.subtotal_minor,
        'total_minor', l.total_minor
      ) order by l.created_at)
      from public.commercial_invoice_lines l where l.invoice_id = i.id
    ), '[]'::jsonb)
  ) order by i.created_at desc), '[]'::jsonb)
  into _invoices
  from (select * from public.commercial_invoices where tenant_id = _t order by created_at desc limit 50) i;

  select jsonb_build_object(
    'wallet_id', w.id,
    'balance_inr', coalesce(w.balance, 0),
    'currency', coalesce(w.currency, 'INR')
  )
  into _wallet
  from public.wallet_accounts w
  where w.owner_type = 'tenant' and w.tenant_id = _t
  limit 1;

  select jsonb_build_object(
    'tenant_id', t.id,
    'name', t.name,
    'slug', t.slug,
    'plan', t.plan,
    'gstin', coalesce(t.gstin, e.gst_number),
    'billing_state', coalesce(t.billing_state, e.hq_city),
    'official_email', e.official_email,
    'custom_domain', t.custom_domain
  )
  into _billing_profile
  from public.tenant_organizations t
  left join public.employers e on e.tenant_id = t.id
  where t.id = _t;

  return jsonb_build_object(
    'tenant_id', _t,
    'billing_profile', _billing_profile,
    'subscription', _usage -> 'subscription',
    'quotas', _usage -> 'quotas',
    'recent_events', _usage -> 'recent_events',
    'invoices', _invoices,
    'wallet', coalesce(_wallet, jsonb_build_object('balance_inr', 0, 'currency', 'INR'))
  );
end $$;
revoke all on function public.get_tenant_commercial_overview(uuid) from public, anon;
grant execute on function public.get_tenant_commercial_overview(uuid) to authenticated, service_role;

-- Admin snapshot helper for Commercial Control Plane UI (single-roundtrip load)
create or replace function public.admin_get_commercial_control_snapshot()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.can_access_super_admin() and not public.has_platform_permission('platform.catalog.read') then
    raise exception 'Unauthorized' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'meters', coalesce((select jsonb_agg(to_jsonb(m) order by m.meter_key) from public.usage_meters m), '[]'::jsonb),
    'features', coalesce((
      select jsonb_agg(to_jsonb(f) || jsonb_build_object('meter_key', m.meter_key) order by f.module_key, f.feature_key)
      from public.commercial_features f
      left join public.usage_meters m on m.id = f.meter_id
    ), '[]'::jsonb),
    'products', coalesce((select jsonb_agg(to_jsonb(p) order by p.product_type, p.display_name) from public.pricing_products p), '[]'::jsonb),
    'versions', coalesce((select jsonb_agg(to_jsonb(v) order by v.created_at desc) from public.pricing_product_versions v), '[]'::jsonb),
    'rate_cards', coalesce((select jsonb_agg(to_jsonb(rc) order by rc.sort_order, rc.created_at) from public.pricing_rate_cards rc), '[]'::jsonb),
    'tiers', coalesce((select jsonb_agg(to_jsonb(t) order by t.rate_card_id, t.tier_number) from public.pricing_tiers t), '[]'::jsonb),
    'subscriptions', coalesce((
      select jsonb_agg(to_jsonb(s) || jsonb_build_object('tenant_name', t.name, 'product_name', p.display_name, 'version_number', v.version_number) order by s.created_at desc)
      from public.commercial_subscriptions s
      join public.tenant_organizations t on t.id = s.tenant_id
      join public.pricing_product_versions v on v.id = s.plan_product_version_id
      join public.pricing_products p on p.id = v.product_id
    ), '[]'::jsonb),
    'contracts', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc) from public.tenant_pricing_contracts c), '[]'::jsonb),
    'approvals', coalesce((select jsonb_agg(to_jsonb(a) order by a.requested_at desc) from public.commercial_approvals a), '[]'::jsonb),
    'invoices', coalesce((select jsonb_agg(to_jsonb(i) order by i.created_at desc) from public.commercial_invoices i), '[]'::jsonb),
    'webhooks', coalesce((select jsonb_agg(to_jsonb(w) order by w.received_at desc) from (select * from public.billing_webhook_inbox order by received_at desc limit 50) w), '[]'::jsonb),
    'audit_events', coalesce((select jsonb_agg(to_jsonb(ae) order by ae.created_at desc) from (select * from public.commercial_audit_events order by created_at desc limit 100) ae), '[]'::jsonb),
    'tenants', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'slug', t.slug, 'plan', t.plan, 'is_active', t.is_active) order by t.name) from public.tenant_organizations t), '[]'::jsonb)
  );
end $$;
revoke all on function public.admin_get_commercial_control_snapshot() from public;
grant execute on function public.admin_get_commercial_control_snapshot() to anon, authenticated;
