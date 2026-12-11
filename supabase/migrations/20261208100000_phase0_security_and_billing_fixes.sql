-- =====================================================================
-- PHASE 0: P0 Security Hardening, Auth Hook Fix & Tenant Wallet Routing
-- Migration: 20261208100000_phase0_security_and_billing_fixes.sql
--
-- Fixes verified repo & live-DB P0 defects without breaking any existing
-- candidate, employer, recruitment, or PGlite regression workflow:
--   1. Fix custom_access_token_hook() variable-shadowing tautology & add
--      tenant_id / tenant_role JWT claims + pinned search_path.
--   2. Pin SET search_path = public on all 14 helper/trigger functions.
--   3. Populate payment_orders.tenant_id for employer orders & fix
--      _fulfill_order() tenant wallet routing for invited tenant admins.
--   4. Add service_purchases.tenant_id & fix purchase_service() so
--      employer SKUs debit tenant wallets (not candidate wallets).
--   5. Fix admin_refund_payment_order() so employer refunds credit the
--      tenant wallet (not a candidate wallet).
--   6. Add conditional platform/tenant ownership check on jobs.
--   7. Seed shadow-mode rollout switches & add lock_super_admin_access().
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Fix custom_access_token_hook() PL/pgSQL shadowing bug
-- ---------------------------------------------------------------------
create or replace function public.custom_access_token_hook(event jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _claims jsonb;
  _uid uuid;
  _user_role text;
  _is_platform_admin boolean := false;
  _tenant_id uuid;
  _tenant_role text;
begin
  _claims := coalesce(event -> 'claims', '{}'::jsonb);
  _uid := nullif(event ->> 'user_id', '')::uuid;

  if _uid is not null then
    select ur.role::text into _user_role
    from public.user_roles ur
    where ur.user_id = _uid
    order by ur.created_at desc
    limit 1;

    select exists (
      select 1 from public.platform_admins pa where pa.user_id = _uid
    ) into _is_platform_admin;

    select m.tenant_id, m.role into _tenant_id, _tenant_role
    from public.tenant_memberships m
    where m.user_id = _uid
    order by (m.role = 'owner') desc, m.created_at asc
    limit 1;
  end if;

  _claims := jsonb_set(_claims, '{app_role}', to_jsonb(coalesce(_user_role, 'employee')));
  _claims := jsonb_set(_claims, '{is_admin}', to_jsonb(_is_platform_admin));
  if _tenant_id is not null then
    _claims := jsonb_set(_claims, '{tenant_id}', to_jsonb(_tenant_id::text));
    _claims := jsonb_set(_claims, '{tenant_role}', to_jsonb(_tenant_role));
  end if;

  return jsonb_set(event, '{claims}', _claims);
end $$;

revoke all on function public.custom_access_token_hook(jsonb) from public, anon, authenticated;
grant execute on function public.custom_access_token_hook(jsonb) to service_role;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'supabase_auth_admin') then
    grant execute on function public.custom_access_token_hook(jsonb) to supabase_auth_admin;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 2. Pin SET search_path = public on functions flagged by Security Advisor
-- ---------------------------------------------------------------------
do $$
declare
  _sig text;
  _sigs text[] := array[
    'public._jsonb_text_array(jsonb)',
    'public.all_http_urls(text[])',
    'public.applications_guard()',
    'public.application_stage_stamp()',
    'public.audit_log_immutable()',
    'public.certifications_protect()',
    'public.employers_protect()',
    'public.is_client_role()',
    'public.jobs_protect()',
    'public.ledger_immutable()',
    'public.proctoring_immutable()',
    'public.profiles_protect()',
    'public.safe_date(text)',
    'public.skills_protect()'
  ];
begin
  foreach _sig in array _sigs loop
    if to_regprocedure(_sig) is not null then
      execute format('alter function %s set search_path = public', _sig);
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 3. Conditional ownership check on employer_job_openings
--    (preserves all 21 live source='platform' jobs while requiring an
--     owner or tenant on every employer-authored job)
-- ---------------------------------------------------------------------
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'chk_jobs_platform_or_owner'
      and conrelid = 'public.employer_job_openings'::regclass
  ) then
    alter table public.employer_job_openings
      add constraint chk_jobs_platform_or_owner
      check (source = 'platform' or tenant_id is not null or user_id is not null) not valid;
    alter table public.employer_job_openings validate constraint chk_jobs_platform_or_owner;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 4. service_purchases.tenant_id + fix purchase_service() wallet routing
-- ---------------------------------------------------------------------
alter table public.service_purchases
  add column if not exists tenant_id uuid references public.tenant_organizations(id) on delete set null;

create index if not exists idx_service_purchases_tenant
  on public.service_purchases(tenant_id, created_at desc)
  where tenant_id is not null;

drop policy if exists "Tenant members read tenant service purchases" on public.service_purchases;
create policy "Tenant members read tenant service purchases" on public.service_purchases
  for select to authenticated
  using (tenant_id is not null and public.is_tenant_member(tenant_id));

drop policy if exists "Tenant billing reads tenant payment orders" on public.payment_orders;
create policy "Tenant billing reads tenant payment orders" on public.payment_orders
  for select to authenticated
  using (tenant_id is not null and public.has_tenant_permission(tenant_id, 'billing.view'));

create or replace function public.purchase_service(p_key text)
returns public.service_purchases
language plpgsql security definer set search_path = public as $$
declare
  _uid uuid := auth.uid();
  _s public.platform_services;
  _w public.wallet_accounts;
  _tenant uuid;
  _grp uuid;
  _p public.service_purchases;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  select * into _s from public.platform_services where key = p_key and is_active;
  if not found then raise exception 'Service not available'; end if;

  if _s.audience = 'employer' then
    -- Resolve caller's tenant wallet if employer/tenant member; fallback to candidate wallet only if caller has no tenant
    select e.tenant_id into _tenant
    from public.employers e
    where e.user_id = _uid and e.tenant_id is not null
    limit 1;

    if _tenant is null then
      select m.tenant_id into _tenant
      from public.tenant_memberships m
      where m.user_id = _uid
      order by (m.role = 'owner') desc, m.created_at asc
      limit 1;
    end if;

    if _tenant is not null then
      if not (
        public.has_tenant_permission(_tenant, 'billing.manage')
        or public.has_tenant_permission(_tenant, 'talent.unlock')
        or public.has_tenant_permission(_tenant, 'job.edit')
      ) then
        raise exception 'Unauthorized: tenant billing or recruitment permission required' using errcode = '42501';
      end if;

      insert into public.wallet_accounts (owner_type, tenant_id)
      values ('tenant', _tenant)
      on conflict (tenant_id) where owner_type = 'tenant' do nothing;

      select * into _w from public.wallet_accounts
      where owner_type = 'tenant' and tenant_id = _tenant;
    else
      _w := public.get_or_create_my_wallet();
    end if;
  else
    _w := public.get_or_create_my_wallet();
  end if;

  _grp := public.wallet_transfer(
    _w.id,
    public._platform_wallet('platform_revenue'),
    _s.price_inr,
    _s.title,
    'service',
    p_key,
    'svc-' || gen_random_uuid()::text
  );

  insert into public.service_purchases (user_id, tenant_id, service_key, amount, tx_group, expires_at)
  values (
    _uid,
    _tenant,
    p_key,
    _s.price_inr,
    _grp,
    case when _s.duration_days is null then null else now() + make_interval(days => _s.duration_days) end
  )
  returning * into _p;

  perform public.push_notification(
    _uid,
    'payment',
    'Purchased: ' || _s.title,
    _s.price_inr || ' INR debited from your ' || case when _tenant is not null then 'organization ' else '' end || 'wallet.',
    case when _tenant is not null then '/talento-pro?view=payment-history&role=employer' else '/talento-pro?view=wallet' end
  );

  if _tenant is not null then
    perform public.log_audit(
      _tenant,
      'service.purchased',
      'service_purchases',
      _p.id::text,
      jsonb_build_object('service_key', p_key, 'amount_inr', _s.price_inr)
    );
  end if;

  return _p;
end $$;

-- ---------------------------------------------------------------------
-- 5. Fix create_payment_order() to populate tenant_id for employer users
--    and fix _fulfill_order() to route invited tenant admins to tenant wallet
-- ---------------------------------------------------------------------
create or replace function public.create_payment_order(
  p_item_type text,
  p_item_id uuid default null,
  p_coupon_code text default null,
  p_buyer_state text default null,
  p_buyer_gstin text default null,
  p_idempotency_key text default null,
  p_gateway text default 'razorpay',
  p_amount numeric default null
)
returns public.payment_orders
language plpgsql security definer set search_path = public as $$
declare
  _uid uuid := auth.uid();
  _order public.payment_orders;
  _base numeric;
  _ref text;
  _coupon public.coupons;
  _disc numeric := 0;
  _taxable numeric;
  _rate numeric;
  _seller text;
  _gst numeric;
  _cgst numeric := 0;
  _sgst numeric := 0;
  _igst numeric := 0;
  _total numeric;
  _key text;
  _gw text := p_gateway;
  _tenant uuid := null;
  _is_emp boolean := false;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  perform public.require_verified_email();
  if p_gateway not in ('razorpay', 'stripe', 'wallet') then raise exception 'Unsupported gateway'; end if;
  if p_buyer_gstin is not null and p_buyer_gstin !~ '^\d{2}[A-Z]{5}\d{4}[A-Z][1-9A-Z]Z[0-9A-Z]$' then
    raise exception 'Invalid GSTIN format';
  end if;
  _key := _uid::text || ':' || coalesce(p_idempotency_key, gen_random_uuid()::text);
  select * into _order from public.payment_orders where idempotency_key = _key;
  if found then return _order; end if;

  perform public.rate_limit_hit('create_order', 30, interval '1 hour');

  -- Resolve tenant context if caller is an employer / tenant member
  select exists (select 1 from public.user_roles where user_id = _uid and role = 'employer') into _is_emp;
  if _is_emp or p_item_type = 'subscription' then
    select e.tenant_id into _tenant from public.employers e where e.user_id = _uid and e.tenant_id is not null limit 1;
    if _tenant is null then
      select m.tenant_id into _tenant
      from public.tenant_memberships m
      where m.user_id = _uid
      order by (m.role = 'owner') desc, m.created_at asc
      limit 1;
    end if;
  end if;

  if p_item_type = 'assessment_journey' then
    select price_inr, title into _base, _ref from public.assessments_catalog where id = p_item_id and kind = 'domain' and is_active;
  elsif p_item_type = 'course' then
    select price_inr, title into _base, _ref from public.lms_courses where id = p_item_id and is_published;
  elsif p_item_type = 'mentor_session' then
    select price_inr, 'Mentor session' into _base, _ref from public.mentor_slots where id = p_item_id and status = 'open' and starts_at > now();
  elsif p_item_type = 'hackathon_ticket' then
    select entry_fee_inr, title into _base, _ref from public.hackathons where id = p_item_id and status = 'open';
  elsif p_item_type = 'wallet_topup' then
    if p_amount is null or p_amount < 10 or p_amount > 100000 then raise exception 'Top-up must be between 10 and 100000'; end if;
    _base := round(p_amount, 2);
    _ref := case when _tenant is not null then 'Organization wallet top-up' else 'Wallet top-up' end;
  else
    raise exception 'Unsupported item type %', p_item_type;
  end if;
  if _base is null then raise exception 'Item not found or unavailable'; end if;

  if p_item_type <> 'wallet_topup' then
    with abandoned as (
      update public.payment_orders set status = 'cancelled'
      where user_id = _uid and item_type = p_item_type and item_id is not distinct from p_item_id
        and status in ('created', 'authorized') and gateway_payment_id is null and created_at < now() - interval '2 minutes'
      returning id)
    delete from public.coupon_redemptions where order_id in (select id from abandoned);
  end if;

  if p_coupon_code is not null and length(trim(p_coupon_code)) > 0 and p_item_type <> 'wallet_topup' then
    select * into _coupon from public.coupons where code = upper(trim(p_coupon_code));
    if not found then raise exception 'Invalid coupon code'; end if;
    perform pg_advisory_xact_lock(hashtextextended('coupon:' || _coupon.id::text || ':' || _uid::text, 0));
    _disc := public._coupon_discount(_coupon, _uid, p_item_type, _base);
  end if;

  _taxable := _base - _disc;
  select (value #>> '{}')::numeric into _rate from public.platform_settings where key = 'gst_rate';
  select value #>> '{}' into _seller from public.platform_settings where key = 'seller_state';
  _rate := coalesce(_rate, 18);
  if p_item_type = 'wallet_topup' then _rate := 0; end if;
  _gst := round(_taxable * _rate / 100, 2);
  if p_buyer_state is not null and lower(trim(p_buyer_state)) = lower(trim(coalesce(_seller, ''))) then
    _cgst := round(_gst / 2, 2); _sgst := _gst - _cgst;
  else
    _igst := _gst;
  end if;
  _total := _taxable + _gst;
  if _total = 0 then _gw := 'free'; end if;

  insert into public.payment_orders (
    user_id, tenant_id, item_type, item_id, item_ref, base_amount, discount_amount, taxable_amount,
    gst_rate, cgst, sgst, igst, total_amount, buyer_state, buyer_gstin, coupon_id, gateway, idempotency_key, status
  )
  values (
    _uid, _tenant, p_item_type, p_item_id, _ref, _base, _disc, _taxable,
    _rate, _cgst, _sgst, _igst, _total, left(p_buyer_state, 60), p_buyer_gstin, _coupon.id, _gw, _key, 'created'
  )
  returning * into _order;

  if _coupon.id is not null and _disc > 0 then
    insert into public.coupon_redemptions (coupon_id, user_id, order_id, amount) values (_coupon.id, _uid, _order.id, _disc);
  end if;

  if _total = 0 then
    perform public._fulfill_order(_order.id, 'free-' || _order.id::text);
    select * into _order from public.payment_orders where id = _order.id;
  end if;
  return _order;
end $$;

create or replace function public._fulfill_order(p_order uuid, p_payment_id text)
returns void language plpgsql security definer set search_path = public as $$
declare
  _o public.payment_orders;
  _w uuid;
  _fy text;
  _tenant uuid;
begin
  select * into _o from public.payment_orders where id = p_order for update;
  if not found then raise exception 'Order not found'; end if;
  if _o.status in ('entitled', 'refunded') then return; end if;

  _fy := case when extract(month from now()) >= 4
              then to_char(now(), 'YY') || to_char(now() + interval '1 year', 'YY')
              else to_char(now() - interval '1 year', 'YY') || to_char(now(), 'YY') end;

  if _o.item_type = 'wallet_topup' then
    _tenant := _o.tenant_id;
    if _tenant is null then
      select e.tenant_id into _tenant from public.employers e where e.user_id = _o.user_id and e.tenant_id is not null limit 1;
    end if;
    if _tenant is null and exists (select 1 from public.user_roles ur where ur.user_id = _o.user_id and ur.role = 'employer') then
      select m.tenant_id into _tenant
      from public.tenant_memberships m
      where m.user_id = _o.user_id
      order by (m.role = 'owner') desc, m.created_at asc
      limit 1;
    end if;

    if _tenant is not null then
      insert into public.wallet_accounts (owner_type, tenant_id)
      values ('tenant', _tenant)
      on conflict (tenant_id) where owner_type = 'tenant' do nothing;
      select id into _w from public.wallet_accounts where owner_type = 'tenant' and tenant_id = _tenant;
    else
      insert into public.wallet_accounts (owner_type, user_id)
      values ('candidate', _o.user_id)
      on conflict (user_id) where owner_type = 'candidate' do nothing;
      select id into _w from public.wallet_accounts where owner_type = 'candidate' and user_id = _o.user_id;
    end if;

    perform public.wallet_transfer(
      public._platform_wallet('platform_float'),
      _w,
      _o.total_amount,
      'Wallet top-up',
      'payment_order',
      _o.id::text,
      'topup-' || _o.id::text
    );
  end if;

  if _o.coupon_id is not null and _o.discount_amount > 0 then
    insert into public.coupon_redemptions (coupon_id, user_id, order_id, amount)
    values (_o.coupon_id, _o.user_id, _o.id, _o.discount_amount) on conflict (order_id) do nothing;
  end if;

  update public.payment_orders
  set
    tenant_id = coalesce(tenant_id, _tenant),
    status = 'entitled',
    gateway_payment_id = coalesce(p_payment_id, gateway_payment_id),
    invoice_number = case when total_amount > 0 and item_type <> 'wallet_topup'
      then 'IAT/' || _fy || '/' || lpad(nextval('public.invoice_seq')::text, 6, '0') end
  where id = p_order
  returning * into _o;

  perform public._grant_referral_reward(_o);
  perform public.push_notification(
    _o.user_id,
    'payment',
    case when _o.item_type = 'wallet_topup' then 'Wallet credited' else 'Payment successful' end,
    coalesce(_o.item_ref, 'Your purchase') || ' (' || _o.total_amount || ' INR)',
    '/talento-pro?view=payment-history',
    jsonb_build_object('order_id', _o.id)
  );
end $$;
revoke execute on function public._fulfill_order(uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 6. Fix admin_refund_payment_order() to credit tenant wallet for employer orders
-- ---------------------------------------------------------------------
create or replace function public.admin_refund_payment_order(
  p_order_id uuid,
  p_reason text default 'Refund issued by Super Admin'
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  _ord public.payment_orders;
  _wallet_id uuid;
  _tenant uuid;
begin
  if not public.can_access_super_admin() then
    raise exception 'Unauthorized: Admin required' using errcode = '42501';
  end if;
  select * into _ord from public.payment_orders where id = p_order_id for update;
  if not found or _ord.status = 'refunded' then return false; end if;

  update public.payment_orders
  set
    status = 'refunded',
    metadata = metadata || jsonb_build_object('refund_reason', p_reason, 'refunded_at', now(), 'refunded_by', auth.uid()),
    updated_at = now()
  where id = p_order_id;

  _tenant := _ord.tenant_id;

  if _ord.total_amount > 0 then
    if _tenant is not null then
      insert into public.wallet_accounts (owner_type, tenant_id)
      values ('tenant', _tenant)
      on conflict (tenant_id) where owner_type = 'tenant' do nothing;

      select id into _wallet_id from public.wallet_accounts
      where owner_type = 'tenant' and tenant_id = _tenant;
    else
      insert into public.wallet_accounts (owner_type, user_id)
      values ('candidate', _ord.user_id)
      on conflict (user_id) where owner_type = 'candidate' do nothing;

      select id into _wallet_id from public.wallet_accounts
      where owner_type = 'candidate' and user_id = _ord.user_id;
    end if;

    if _wallet_id is not null then
      perform public.wallet_transfer(
        public._platform_wallet('platform_revenue'),
        _wallet_id,
        _ord.total_amount,
        'Refund: ' || coalesce(_ord.item_ref, _ord.item_type),
        'refund',
        p_order_id::text,
        'rfnd-' || p_order_id::text
      );
    end if;
  end if;

  perform public.push_notification(
    _ord.user_id,
    'payment',
    'Refund processed',
    '₹' || _ord.total_amount || ' credited to your ' || case when _tenant is not null then 'organization ' else '' end || 'TalentCIR wallet (' || coalesce(p_reason, 'Admin refund') || ').',
    case when _tenant is not null then '/talento-pro?view=payment-history&role=employer' else '/talento-pro?view=wallet' end
  );

  perform public.log_audit(
    _tenant, 'payment.refunded', 'payment_orders', p_order_id::text,
    jsonb_build_object('amount', _ord.total_amount, 'reason', p_reason, 'wallet_owner', case when _tenant is not null then 'tenant' else 'candidate' end)
  );
  return true;
end $$;
revoke all on function public.admin_refund_payment_order(uuid, text) from public;
grant execute on function public.admin_refund_payment_order(uuid, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 7. Shadow-mode rollout flags & Super Admin strict lockdown helper
-- ---------------------------------------------------------------------
insert into public.platform_settings (key, value) values
  ('commercial_enforcement_enabled', 'false'::jsonb),
  ('commercial_enforce_job_promotion', 'false'::jsonb),
  ('allow_dual_candidate_employer', 'false'::jsonb),
  ('super_admin_strict_mode', 'false'::jsonb)
on conflict (key) do nothing;

-- One-step audited lockdown helper: seeds a verified user into platform_admins
-- and activates super_admin_strict_mode so anonymous access is permanently disabled.
create or replace function public.lock_super_admin_access(p_admin_email text)
returns jsonb
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  _target_uid uuid;
begin
  if auth.role() <> 'service_role' and not public.is_admin() then
    raise exception 'Unauthorized: service_role or existing platform admin required' using errcode = '42501';
  end if;

  select id into _target_uid
  from auth.users
  where lower(email) = lower(trim(coalesce(p_admin_email, '')))
  limit 1;

  if _target_uid is null then
    raise exception 'No user found for email %', p_admin_email using errcode = 'P0002';
  end if;

  insert into public.platform_admins (user_id) values (_target_uid)
  on conflict (user_id) do nothing;

  insert into public.platform_settings (key, value, updated_at)
  values ('super_admin_strict_mode', 'true'::jsonb, now())
  on conflict (key) do update set value = 'true'::jsonb, updated_at = now();

  perform public.log_audit(
    null,
    'security.super_admin_locked',
    'platform_admins',
    _target_uid::text,
    jsonb_build_object('admin_email', lower(trim(p_admin_email)))
  );

  return jsonb_build_object('locked', true, 'admin_user_id', _target_uid);
end $$;
revoke all on function public.lock_super_admin_access(text) from public, anon, authenticated;
grant execute on function public.lock_super_admin_access(text) to service_role;

-- Update can_access_super_admin() to honor super_admin_strict_mode even if platform_admins is emptied
create or replace function public.can_access_super_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    auth.role() = 'service_role'
    or public.is_admin()
    or (
      not exists (select 1 from public.platform_admins)
      and coalesce((select (value #>> '{}')::boolean from public.platform_settings where key = 'super_admin_strict_mode'), false) = false
    )
$$;
