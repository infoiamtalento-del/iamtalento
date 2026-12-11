-- =====================================================================
-- PHASE 2: Additive B2B Commercial Engine Schema, Immutability Triggers,
--          Catalog & Pricing Studio RPCs, Approvals, and Simulator
-- Migration: 20261208100200_phase2_commercial_catalog.sql
--
-- Non-destructive & additive: preserves employer_subscriptions,
-- payment_orders, wallet_accounts, wallet_ledger_entries,
-- platform_services, service_purchases, talent_packages, and coupons.
-- All new monetary values use BIGINT integer minor units (INR paise).
-- All usage quantities use NUMERIC(24,8).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Usage Meters & Commercial Features Catalog
-- ---------------------------------------------------------------------
create table if not exists public.usage_meters (
  id uuid primary key default gen_random_uuid(),
  meter_key text not null unique,
  display_name text not null,
  description text,
  event_name text not null,
  aggregation text not null check (aggregation in ('sum', 'count', 'max', 'last', 'unique_count', 'duration')),
  unit_key text not null,
  period_unit text not null default 'billing_period'
    check (period_unit in ('minute', 'hour', 'day', 'week', 'month', 'billing_period', 'lifetime')),
  event_schema_version integer not null default 1,
  event_schema jsonb not null default '{}'::jsonb,
  dimensions jsonb not null default '[]'::jsonb,
  dedupe_required boolean not null default true,
  status text not null default 'draft' check (status in ('draft', 'active', 'deprecated', 'retired')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.commercial_features (
  id uuid primary key default gen_random_uuid(),
  feature_key text not null unique,
  module_key text not null,
  display_name text not null,
  description text,
  entitlement_type text not null check (entitlement_type in ('boolean', 'static', 'metered', 'quantity')),
  unit_key text,
  meter_id uuid references public.usage_meters(id),
  is_billable boolean not null default false,
  is_customer_visible boolean not null default true,
  backend_enforcement_ref text,
  status text not null default 'draft' check (status in ('draft', 'active', 'deprecated', 'retired')),
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((entitlement_type = 'metered' and meter_id is not null) or entitlement_type <> 'metered')
);

-- ---------------------------------------------------------------------
-- 2. Product Catalog, Immutable Versions, Rate Cards & Pricing Tiers
-- ---------------------------------------------------------------------
create table if not exists public.pricing_products (
  id uuid primary key default gen_random_uuid(),
  product_key text not null unique,
  product_type text not null check (product_type in ('plan', 'addon', 'one_time', 'credit_pack', 'service')),
  display_name text not null,
  description text,
  audience text not null default 'employer' check (audience in ('candidate', 'employer', 'platform', 'all')),
  is_public boolean not null default false,
  status text not null default 'draft' check (status in ('draft', 'active', 'archived')),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.pricing_product_versions (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.pricing_products(id),
  version_number integer not null check (version_number > 0),
  currency char(3) not null default 'INR',
  billing_interval text not null default 'month'
    check (billing_interval in ('one_time', 'day', 'week', 'month', 'year', 'custom')),
  interval_count integer not null default 1 check (interval_count > 0),
  status text not null default 'draft' check (status in ('draft', 'scheduled', 'published', 'archived')),
  effective_from timestamptz,
  effective_until timestamptz,
  grandfather_existing boolean not null default true,
  sac_code text not null default '998314',
  tax_category text not null default 'saas_digital_service',
  change_summary text,
  created_by uuid references auth.users(id) on delete set null,
  approved_by uuid references auth.users(id) on delete set null,
  published_at timestamptz,
  created_at timestamptz not null default now(),
  unique (product_id, version_number),
  check (effective_until is null or effective_from is null or effective_until > effective_from)
);

create table if not exists public.pricing_rate_cards (
  id uuid primary key default gen_random_uuid(),
  product_version_id uuid not null references public.pricing_product_versions(id) on delete cascade,
  feature_id uuid references public.commercial_features(id),
  line_item_key text not null,
  invoice_label text not null,
  pricing_model text not null check (pricing_model in (
    'flat', 'per_unit', 'per_seat', 'tiered_graduated', 'tiered_volume', 'package', 'cost_plus', 'one_time'
  )),
  price_amount_minor bigint not null default 0 check (price_amount_minor >= 0),
  setup_fee_minor bigint not null default 0 check (setup_fee_minor >= 0),
  unit_key text,
  included_quantity numeric(24,8) not null default 0 check (included_quantity >= 0),
  hard_limit_quantity numeric(24,8),
  limit_policy text not null default 'hard_stop'
    check (limit_policy in ('hard_stop', 'soft_limit', 'bill_overage', 'grace_allowance', 'prepaid_only', 'unlimited')),
  grace_quantity numeric(24,8) not null default 0 check (grace_quantity >= 0),
  overage_enabled boolean not null default false,
  overage_unit_amount_minor bigint check (overage_unit_amount_minor is null or overage_unit_amount_minor >= 0),
  package_size numeric(24,8),
  package_price_minor bigint check (package_price_minor is null or package_price_minor >= 0),
  markup_basis_points integer check (markup_basis_points is null or markup_basis_points >= 0),
  reset_period text not null default 'billing_period'
    check (reset_period in ('never', 'daily', 'weekly', 'monthly', 'billing_period', 'lifetime')),
  rollover_enabled boolean not null default false,
  rollover_cap numeric(24,8),
  proration_policy text not null default 'none' check (proration_policy in ('none', 'daily', 'immediate', 'next_period')),
  sort_order integer not null default 0,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  unique (product_version_id, line_item_key),
  unique (id, product_version_id),
  check (hard_limit_quantity is null or hard_limit_quantity >= 0),
  check (package_size is null or package_size > 0),
  check (pricing_model <> 'package' or (package_size is not null and package_price_minor is not null)),
  check (pricing_model <> 'cost_plus' or markup_basis_points is not null)
);

create table if not exists public.pricing_tiers (
  id uuid primary key default gen_random_uuid(),
  rate_card_id uuid not null references public.pricing_rate_cards(id) on delete cascade,
  tier_number integer not null check (tier_number > 0),
  unit_from numeric(24,8) not null check (unit_from >= 0),
  unit_to numeric(24,8),
  unit_amount_minor bigint not null default 0 check (unit_amount_minor >= 0),
  flat_amount_minor bigint not null default 0 check (flat_amount_minor >= 0),
  unique (rate_card_id, tier_number),
  check (unit_to is null or unit_to > unit_from)
);

-- ---------------------------------------------------------------------
-- 3. Negotiated Customer Contracts, Subscriptions & Feature Overrides
-- ---------------------------------------------------------------------
create table if not exists public.tenant_pricing_contracts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  contract_key text not null,
  name text not null,
  currency char(3) not null default 'INR',
  status text not null default 'draft' check (status in ('draft', 'pending_approval', 'active', 'expired', 'terminated')),
  starts_at timestamptz not null,
  ends_at timestamptz,
  minimum_commitment_minor bigint check (minimum_commitment_minor is null or minimum_commitment_minor >= 0),
  external_contract_ref text,
  reason text not null,
  created_by uuid references auth.users(id) on delete set null,
  approved_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  check (ends_at is null or ends_at > starts_at),
  unique (tenant_id, contract_key),
  unique (id, tenant_id)
);

create table if not exists public.tenant_pricing_overrides (
  id uuid primary key default gen_random_uuid(),
  contract_id uuid not null references public.tenant_pricing_contracts(id) on delete cascade,
  feature_id uuid not null references public.commercial_features(id),
  override_type text not null check (override_type in (
    'unit_price', 'included_quantity', 'hard_limit', 'boolean_access', 'static_config', 'limit_policy'
  )),
  value_json jsonb not null,
  effective_from timestamptz not null,
  effective_until timestamptz,
  created_at timestamptz not null default now(),
  check (effective_until is null or effective_until > effective_from)
);

create table if not exists public.commercial_subscriptions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  plan_product_version_id uuid not null references public.pricing_product_versions(id),
  contract_id uuid,
  status text not null default 'pending' check (status in (
    'draft', 'pending', 'trialing', 'active', 'past_due', 'grace_period', 'suspended',
    'cancel_at_period_end', 'cancelled', 'expired'
  )),
  currency char(3) not null default 'INR',
  billing_interval text not null default 'month' check (billing_interval in ('day', 'week', 'month', 'year', 'custom')),
  interval_count integer not null default 1 check (interval_count > 0),
  current_period_start timestamptz,
  current_period_end timestamptz,
  trial_start timestamptz,
  trial_end timestamptz,
  scheduled_product_version_id uuid references public.pricing_product_versions(id),
  scheduled_change_at timestamptz,
  cancel_at_period_end boolean not null default false,
  cancelled_at timestamptz,
  suspended_at timestamptz,
  provider text not null default 'internal' check (provider in ('internal', 'razorpay', 'stripe', 'wallet', 'manual')),
  provider_customer_id text,
  provider_subscription_id text,
  external_order_id uuid references public.payment_orders(id),
  is_primary boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  constraint fk_sub_contract_same_tenant
    foreign key (contract_id, tenant_id) references public.tenant_pricing_contracts(id, tenant_id),
  check (current_period_end is null or current_period_start is null or current_period_end > current_period_start)
);

create unique index if not exists uq_primary_live_tenant_subscription
  on public.commercial_subscriptions(tenant_id)
  where is_primary = true and status in ('trialing', 'active', 'past_due', 'grace_period', 'suspended', 'cancel_at_period_end');

create index if not exists idx_commercial_subscriptions_tenant_status
  on public.commercial_subscriptions(tenant_id, status);

create table if not exists public.commercial_subscription_items (
  id uuid primary key default gen_random_uuid(),
  subscription_id uuid not null references public.commercial_subscriptions(id) on delete cascade,
  product_version_id uuid not null references public.pricing_product_versions(id),
  rate_card_id uuid not null,
  quantity numeric(24,8) not null default 1 check (quantity > 0),
  starts_at timestamptz not null default now(),
  ends_at timestamptz,
  status text not null default 'active' check (status in ('active', 'scheduled', 'cancelled', 'expired')),
  provider_item_id text,
  created_at timestamptz not null default now(),
  constraint fk_sub_item_rate_card_same_version
    foreign key (rate_card_id, product_version_id) references public.pricing_rate_cards(id, product_version_id),
  check (ends_at is null or ends_at > starts_at)
);

create table if not exists public.tenant_feature_overrides (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  feature_id uuid not null references public.commercial_features(id),
  enabled boolean,
  limit_quantity numeric(24,8),
  static_config jsonb,
  limit_policy text check (limit_policy in ('hard_stop', 'soft_limit', 'bill_overage', 'grace_allowance', 'prepaid_only', 'unlimited')),
  reason text not null,
  ticket_reference text,
  starts_at timestamptz not null default now(),
  expires_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  approved_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  check (expires_at is null or expires_at > starts_at)
);
create index if not exists idx_tenant_feature_overrides_lookup
  on public.tenant_feature_overrides(tenant_id, feature_id, starts_at desc);

-- ---------------------------------------------------------------------
-- 4. Usage Events, Period Aggregates, Atomic Reservations & Credit Ledger
-- ---------------------------------------------------------------------
create table if not exists public.tenant_usage_events (
  id uuid primary key default gen_random_uuid(),
  event_id text not null unique,
  idempotency_key text not null unique,
  tenant_id uuid not null references public.tenant_organizations(id),
  actor_user_id uuid references auth.users(id) on delete set null,
  subject_type text,
  subject_id text,
  feature_id uuid not null references public.commercial_features(id),
  meter_id uuid references public.usage_meters(id),
  event_name text not null,
  quantity numeric(24,8) not null check (quantity >= 0),
  unit_key text not null,
  occurred_at timestamptz not null,
  ingested_at timestamptz not null default now(),
  source_service text not null,
  schema_version integer not null default 1,
  event_status text not null default 'accepted'
    check (event_status in ('accepted', 'duplicate', 'rejected', 'adjustment', 'reconciled')),
  cost_amount_minor bigint,
  currency char(3),
  attributes jsonb not null default '{}'::jsonb,
  outbox_event_id uuid,
  created_at timestamptz not null default now()
);
create index if not exists idx_usage_events_tenant_feature_time
  on public.tenant_usage_events(tenant_id, feature_id, occurred_at desc);
create index if not exists idx_usage_events_tenant_meter_time
  on public.tenant_usage_events(tenant_id, meter_id, occurred_at desc);

create table if not exists public.usage_period_aggregates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  feature_id uuid not null references public.commercial_features(id),
  meter_id uuid references public.usage_meters(id),
  period_start timestamptz not null,
  period_end timestamptz not null,
  unit_key text not null,
  used_quantity numeric(24,8) not null default 0,
  reserved_quantity numeric(24,8) not null default 0,
  included_quantity numeric(24,8) not null default 0,
  overage_quantity numeric(24,8) not null default 0,
  updated_at timestamptz not null default now(),
  unique (tenant_id, feature_id, period_start, period_end, unit_key),
  check (period_end > period_start),
  check (used_quantity >= 0 and reserved_quantity >= 0 and included_quantity >= 0 and overage_quantity >= 0)
);

create table if not exists public.usage_quota_reservations (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  feature_id uuid not null references public.commercial_features(id),
  period_start timestamptz not null,
  period_end timestamptz not null,
  reservation_key text not null unique,
  requested_quantity numeric(24,8) not null check (requested_quantity > 0),
  committed_quantity numeric(24,8) not null default 0 check (committed_quantity >= 0),
  status text not null default 'reserved' check (status in ('reserved', 'committed', 'released', 'expired')),
  actor_user_id uuid references auth.users(id) on delete set null,
  resource_type text,
  resource_id text,
  expires_at timestamptz not null,
  usage_event_id uuid references public.tenant_usage_events(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (period_end > period_start),
  check (committed_quantity <= requested_quantity)
);
create index if not exists idx_quota_reservations_pending
  on public.usage_quota_reservations(tenant_id, feature_id, status, expires_at);

-- Separate Usage Credits (NEVER mixed with monetary wallet_accounts)
create table if not exists public.usage_credit_accounts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  feature_id uuid not null references public.commercial_features(id),
  unit_key text not null,
  created_at timestamptz not null default now(),
  unique (tenant_id, feature_id, unit_key)
);

create table if not exists public.usage_credit_ledger (
  id bigint generated always as identity primary key,
  account_id uuid not null references public.usage_credit_accounts(id),
  entry_type text not null check (entry_type in ('grant', 'consume', 'expire', 'adjustment', 'refund', 'reserve', 'release')),
  quantity numeric(24,8) not null check (quantity > 0),
  source_type text not null,
  source_id text,
  idempotency_key text not null unique,
  expires_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  reason text not null,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists idx_usage_credit_ledger_account_time
  on public.usage_credit_ledger(account_id, created_at);

-- ---------------------------------------------------------------------
-- 5. Indian GST-Compliant Commercial Invoices, Payments & Webhooks
-- ---------------------------------------------------------------------
create table if not exists public.invoice_sequences (
  financial_year text not null,
  doc_type text not null default 'invoice' check (doc_type in ('invoice', 'credit_note')),
  last_seq bigint not null default 0 check (last_seq >= 0),
  updated_at timestamptz not null default now(),
  primary key (financial_year, doc_type)
);

create table if not exists public.commercial_invoices (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  subscription_id uuid,
  invoice_number text not null unique,
  financial_year text not null,
  currency char(3) not null default 'INR',
  period_start timestamptz,
  period_end timestamptz,
  status text not null default 'draft'
    check (status in ('draft', 'finalized', 'open', 'paid', 'past_due', 'void', 'uncollectible', 'refunded')),
  subtotal_minor bigint not null default 0,
  discount_minor bigint not null default 0,
  taxable_minor bigint not null default 0,
  gst_rate numeric(5,2) not null default 18.00,
  cgst_minor bigint not null default 0,
  sgst_minor bigint not null default 0,
  igst_minor bigint not null default 0,
  tax_minor bigint not null default 0,
  total_minor bigint not null default 0,
  amount_paid_minor bigint not null default 0,
  amount_due_minor bigint not null default 0,
  buyer_state text,
  buyer_gstin text,
  seller_snapshot jsonb not null default '{}'::jsonb,
  buyer_snapshot jsonb not null default '{}'::jsonb,
  billing_snapshot jsonb not null default '{}'::jsonb,
  pdf_path text,
  credit_note_for_invoice_id uuid references public.commercial_invoices(id),
  finalized_at timestamptz,
  due_at timestamptz,
  created_at timestamptz not null default now(),
  constraint fk_invoice_sub_same_tenant
    foreign key (subscription_id, tenant_id) references public.commercial_subscriptions(id, tenant_id),
  check (period_end is null or period_start is null or period_end > period_start)
);
create index if not exists idx_commercial_invoices_tenant_status
  on public.commercial_invoices(tenant_id, status, created_at desc);

create table if not exists public.commercial_invoice_lines (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references public.commercial_invoices(id) on delete cascade,
  product_key text,
  product_name_snapshot text not null,
  feature_key text,
  rate_card_id uuid references public.pricing_rate_cards(id),
  line_type text not null check (line_type in (
    'recurring', 'seat', 'usage', 'addon', 'one_time', 'discount', 'credit', 'adjustment', 'tax'
  )),
  description text not null,
  period_start timestamptz,
  period_end timestamptz,
  quantity numeric(24,8) not null default 1,
  unit_key text,
  unit_amount_minor bigint not null default 0,
  subtotal_minor bigint not null default 0,
  discount_minor bigint not null default 0,
  tax_rate numeric(9,6) not null default 0,
  tax_minor bigint not null default 0,
  total_minor bigint not null default 0,
  source_usage_period_id uuid references public.usage_period_aggregates(id),
  source_reference jsonb not null default '{}'::jsonb,
  price_snapshot jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists idx_invoice_lines_invoice on public.commercial_invoice_lines(invoice_id);

create table if not exists public.commercial_invoice_payments (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references public.commercial_invoices(id),
  payment_order_id uuid not null references public.payment_orders(id),
  applied_amount_minor bigint not null check (applied_amount_minor >= 0),
  created_at timestamptz not null default now(),
  unique (invoice_id, payment_order_id)
);

create table if not exists public.billing_webhook_inbox (
  id uuid primary key default gen_random_uuid(),
  provider text not null check (provider in ('razorpay', 'stripe', 'wallet', 'manual')),
  provider_event_id text not null,
  event_type text not null,
  payload jsonb not null,
  signature_verified boolean not null default false,
  status text not null default 'received' check (status in ('received', 'processing', 'processed', 'failed', 'ignored')),
  received_at timestamptz not null default now(),
  processed_at timestamptz,
  error_message text,
  unique (provider, provider_event_id)
);

create table if not exists public.billing_adjustments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenant_organizations(id),
  invoice_id uuid references public.commercial_invoices(id),
  adjustment_type text not null check (adjustment_type in ('credit', 'debit', 'refund', 'usage_correction', 'writeoff')),
  amount_minor bigint not null check (amount_minor >= 0),
  currency char(3) not null default 'INR',
  reason text not null,
  source_event_id uuid references public.tenant_usage_events(id),
  created_by uuid references auth.users(id) on delete set null,
  approved_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 6. Approvals, Transactional Outbox, Alerts & Immutable Audit
-- ---------------------------------------------------------------------
create table if not exists public.commercial_approvals (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid references public.tenant_organizations(id),
  approval_type text not null check (approval_type in (
    'price_publish', 'contract_activate', 'price_override', 'credit_adjustment',
    'refund', 'quota_override', 'subscription_migration', 'invoice_writeoff'
  )),
  target_type text not null,
  target_id text not null,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'cancelled')),
  requested_by uuid not null references auth.users(id),
  decided_by uuid references auth.users(id),
  reason text not null,
  request_snapshot jsonb not null,
  decision_notes text,
  idempotency_key text not null unique,
  requested_at timestamptz not null default now(),
  decided_at timestamptz,
  check (decided_by is null or decided_by <> requested_by)
);
create index if not exists idx_commercial_approvals_pending
  on public.commercial_approvals(status, requested_at) where status = 'pending';

create table if not exists public.commercial_outbox_events (
  id uuid primary key default gen_random_uuid(),
  aggregate_type text not null,
  aggregate_id text not null,
  event_type text not null,
  schema_version integer not null default 1,
  payload jsonb not null,
  idempotency_key text not null unique,
  occurred_at timestamptz not null default now(),
  available_at timestamptz not null default now(),
  processed_at timestamptz,
  attempt_count integer not null default 0 check (attempt_count >= 0),
  last_error text
);
create index if not exists idx_commercial_outbox_pending
  on public.commercial_outbox_events(available_at, occurred_at) where processed_at is null;

create table if not exists public.usage_alert_rules (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid references public.tenant_organizations(id),
  feature_id uuid references public.commercial_features(id),
  threshold_percent numeric(5,2) not null check (threshold_percent > 0 and threshold_percent <= 1000),
  alert_type text not null check (alert_type in ('usage_percent', 'spend_minor', 'credit_low', 'hard_limit', 'payment_failed', 'renewal')),
  channels jsonb not null default '["in_app","email"]'::jsonb,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.commercial_audit_events (
  id bigint generated always as identity primary key,
  actor_user_id uuid references auth.users(id) on delete set null,
  actor_scope text not null check (actor_scope in ('platform', 'tenant', 'system', 'provider')),
  tenant_id uuid references public.tenant_organizations(id),
  action_key text not null,
  entity_type text not null,
  entity_id text,
  reason text,
  request_id text,
  before_state jsonb,
  after_state jsonb,
  approval_reference text,
  created_at timestamptz not null default now()
);
create index if not exists idx_commercial_audit_tenant_time
  on public.commercial_audit_events(tenant_id, created_at desc);

-- ---------------------------------------------------------------------
-- 7. DB-Enforced Immutability Triggers (Strict Governance)
-- ---------------------------------------------------------------------
create or replace function public.trg_reject_mutation()
returns trigger language plpgsql set search_path = public as $$
begin
  raise exception 'Table % is append-only and immutable', tg_table_name using errcode = '42501';
end $$;

create or replace function public.trg_guard_published_product_version()
returns trigger language plpgsql set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.status in ('published', 'archived') then
      raise exception 'Published or archived product versions cannot be deleted' using errcode = '42501';
    end if;
    return old;
  end if;

  if old.status in ('published', 'archived') then
    -- Only allow published -> archived status transition; all pricing & contract attributes are immutable
    if old.status = 'published' and new.status = 'archived'
       and new.product_id = old.product_id
       and new.version_number = old.version_number
       and new.currency = old.currency
       and new.billing_interval = old.billing_interval
       and new.interval_count = old.interval_count
       and new.sac_code = old.sac_code
       and new.published_at is not distinct from old.published_at then
      return new;
    end if;
    raise exception 'Published product version % is immutable; create a new version instead', old.id using errcode = '42501';
  end if;
  return new;
end $$;

create or replace function public.trg_guard_published_rate_card()
returns trigger language plpgsql set search_path = public as $$
declare
  _ver_id uuid := case when tg_op = 'DELETE' then old.product_version_id else new.product_version_id end;
  _st text;
begin
  select status into _st from public.pricing_product_versions where id = _ver_id;
  if _st in ('published', 'archived') then
    raise exception 'Rate cards on published/archived product version % are immutable', _ver_id using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

create or replace function public.trg_guard_published_tier()
returns trigger language plpgsql set search_path = public as $$
declare
  _rc_id uuid := case when tg_op = 'DELETE' then old.rate_card_id else new.rate_card_id end;
  _st text;
begin
  select v.status into _st
  from public.pricing_rate_cards rc
  join public.pricing_product_versions v on v.id = rc.product_version_id
  where rc.id = _rc_id;
  if _st in ('published', 'archived') then
    raise exception 'Pricing tiers on a published/archived product version are immutable' using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

create or replace function public.trg_guard_finalized_invoice()
returns trigger language plpgsql set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.status <> 'draft' then
      raise exception 'Finalized invoice % cannot be deleted', old.invoice_number using errcode = '42501';
    end if;
    return old;
  end if;

  if old.status <> 'draft' then
    if new.invoice_number <> old.invoice_number
       or new.tenant_id <> old.tenant_id
       or new.currency <> old.currency
       or new.subtotal_minor <> old.subtotal_minor
       or new.discount_minor <> old.discount_minor
       or new.taxable_minor <> old.taxable_minor
       or new.cgst_minor <> old.cgst_minor
       or new.sgst_minor <> old.sgst_minor
       or new.igst_minor <> old.igst_minor
       or new.tax_minor <> old.tax_minor
       or new.total_minor <> old.total_minor
       or new.seller_snapshot is distinct from old.seller_snapshot
       or new.buyer_snapshot is distinct from old.buyer_snapshot then
      raise exception 'Finalized invoice % financial fields are immutable; issue a billing_adjustment / credit note instead', old.invoice_number using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

create or replace function public.trg_guard_finalized_invoice_line()
returns trigger language plpgsql set search_path = public as $$
declare
  _inv_id uuid := case when tg_op = 'DELETE' then old.invoice_id else new.invoice_id end;
  _st text;
begin
  select status into _st from public.commercial_invoices where id = _inv_id;
  if _st is not null and _st <> 'draft' then
    raise exception 'Invoice lines on finalized invoice % are immutable', _inv_id using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

drop trigger if exists trg_pricing_version_immutable on public.pricing_product_versions;
create trigger trg_pricing_version_immutable
  before update or delete on public.pricing_product_versions
  for each row execute function public.trg_guard_published_product_version();

drop trigger if exists trg_pricing_rate_card_immutable on public.pricing_rate_cards;
create trigger trg_pricing_rate_card_immutable
  before insert or update or delete on public.pricing_rate_cards
  for each row execute function public.trg_guard_published_rate_card();

drop trigger if exists trg_pricing_tier_immutable on public.pricing_tiers;
create trigger trg_pricing_tier_immutable
  before insert or update or delete on public.pricing_tiers
  for each row execute function public.trg_guard_published_tier();

drop trigger if exists trg_usage_events_immutable on public.tenant_usage_events;
create trigger trg_usage_events_immutable
  before update or delete on public.tenant_usage_events
  for each row execute function public.trg_reject_mutation();

drop trigger if exists trg_usage_credit_ledger_immutable on public.usage_credit_ledger;
create trigger trg_usage_credit_ledger_immutable
  before update or delete on public.usage_credit_ledger
  for each row execute function public.trg_reject_mutation();

drop trigger if exists trg_invoice_finalized_immutable on public.commercial_invoices;
create trigger trg_invoice_finalized_immutable
  before update or delete on public.commercial_invoices
  for each row execute function public.trg_guard_finalized_invoice();

drop trigger if exists trg_invoice_lines_immutable on public.commercial_invoice_lines;
create trigger trg_invoice_lines_immutable
  before insert or update or delete on public.commercial_invoice_lines
  for each row execute function public.trg_guard_finalized_invoice_line();

drop trigger if exists trg_commercial_audit_immutable on public.commercial_audit_events;
create trigger trg_commercial_audit_immutable
  before update or delete on public.commercial_audit_events
  for each row execute function public.trg_reject_mutation();

-- ---------------------------------------------------------------------
-- 8. Row Level Security across ALL 25 Commercial Tables
-- ---------------------------------------------------------------------
do $$
declare
  _tbl text;
  _tables text[] := array[
    'usage_meters', 'commercial_features', 'pricing_products', 'pricing_product_versions',
    'pricing_rate_cards', 'pricing_tiers', 'tenant_pricing_contracts', 'tenant_pricing_overrides',
    'commercial_subscriptions', 'commercial_subscription_items', 'tenant_feature_overrides',
    'tenant_usage_events', 'usage_period_aggregates', 'usage_quota_reservations',
    'usage_credit_accounts', 'usage_credit_ledger', 'invoice_sequences',
    'commercial_invoices', 'commercial_invoice_lines', 'commercial_invoice_payments',
    'billing_webhook_inbox', 'billing_adjustments', 'commercial_approvals',
    'commercial_outbox_events', 'usage_alert_rules', 'commercial_audit_events'
  ];
begin
  foreach _tbl in array _tables loop
    execute format('alter table public.%I enable row level security', _tbl);
    execute format('alter table public.%I force row level security', _tbl);
  end loop;
end $$;

-- Catalog read policies: split anon (pure predicate, no auth-only helper call) from authenticated
create policy "Anon reads active features" on public.commercial_features
  for select to anon
  using (status = 'active');

create policy "Authenticated reads active features" on public.commercial_features
  for select to authenticated
  using (status = 'active' or public.has_platform_permission('platform.catalog.read'));

create policy "Catalog readers view usage meters" on public.usage_meters
  for select to authenticated
  using (status = 'active' or public.has_platform_permission('platform.catalog.read'));

create policy "Anon reads active public products" on public.pricing_products
  for select to anon
  using (status = 'active' and is_public);

create policy "Authenticated reads active public products" on public.pricing_products
  for select to authenticated
  using ((status = 'active' and is_public) or public.has_platform_permission('platform.catalog.read'));

create policy "Anon reads published public versions" on public.pricing_product_versions
  for select to anon
  using (
    status = 'published'
    and exists (select 1 from public.pricing_products p where p.id = product_id and p.status = 'active' and p.is_public)
  );

create policy "Authenticated reads published public versions" on public.pricing_product_versions
  for select to authenticated
  using (
    (status = 'published' and exists (select 1 from public.pricing_products p where p.id = product_id and p.status = 'active' and p.is_public))
    or public.has_platform_permission('platform.catalog.read')
  );

create policy "Anon reads published rate cards" on public.pricing_rate_cards
  for select to anon
  using (
    exists (
      select 1 from public.pricing_product_versions v
      join public.pricing_products p on p.id = v.product_id
      where v.id = product_version_id and v.status = 'published' and p.status = 'active' and p.is_public
    )
  );

create policy "Authenticated reads published rate cards" on public.pricing_rate_cards
  for select to authenticated
  using (
    exists (
      select 1 from public.pricing_product_versions v
      join public.pricing_products p on p.id = v.product_id
      where v.id = product_version_id and v.status = 'published' and p.status = 'active' and p.is_public
    )
    or public.has_platform_permission('platform.catalog.read')
  );

create policy "Anon reads published tiers" on public.pricing_tiers
  for select to anon
  using (
    exists (
      select 1 from public.pricing_rate_cards rc
      join public.pricing_product_versions v on v.id = rc.product_version_id
      join public.pricing_products p on p.id = v.product_id
      where rc.id = rate_card_id and v.status = 'published' and p.status = 'active' and p.is_public
    )
  );

create policy "Authenticated reads published tiers" on public.pricing_tiers
  for select to authenticated
  using (
    exists (
      select 1 from public.pricing_rate_cards rc
      join public.pricing_product_versions v on v.id = rc.product_version_id
      join public.pricing_products p on p.id = v.product_id
      where rc.id = rate_card_id and v.status = 'published' and p.status = 'active' and p.is_public
    )
    or public.has_platform_permission('platform.catalog.read')
  );

-- Tenant-scoped commercial read policies (strict isolation)
create policy "Tenant reads own subscriptions" on public.commercial_subscriptions
  for select to authenticated
  using (public.is_tenant_member(tenant_id) or public.has_platform_permission('platform.tenant.commercial.read'));

create policy "Tenant reads own subscription items" on public.commercial_subscription_items
  for select to authenticated
  using (
    exists (select 1 from public.commercial_subscriptions s where s.id = subscription_id and public.is_tenant_member(s.tenant_id))
    or public.has_platform_permission('platform.tenant.commercial.read')
  );

create policy "Tenant billing reads own contracts" on public.tenant_pricing_contracts
  for select to authenticated
  using (public.has_tenant_permission(tenant_id, 'billing.view') or public.has_platform_permission('platform.tenant.commercial.read'));

create policy "Tenant billing reads own contract overrides" on public.tenant_pricing_overrides
  for select to authenticated
  using (
    exists (select 1 from public.tenant_pricing_contracts c where c.id = contract_id and public.has_tenant_permission(c.tenant_id, 'billing.view'))
    or public.has_platform_permission('platform.tenant.commercial.read')
  );

create policy "Tenant reads own feature overrides" on public.tenant_feature_overrides
  for select to authenticated
  using (public.is_tenant_member(tenant_id) or public.has_platform_permission('platform.tenant.commercial.read'));

create policy "Tenant reads own usage events" on public.tenant_usage_events
  for select to authenticated
  using (public.has_tenant_permission(tenant_id, 'commercial.usage.view') or public.has_platform_permission('platform.usage.read'));

create policy "Tenant reads own usage aggregates" on public.usage_period_aggregates
  for select to authenticated
  using (public.is_tenant_member(tenant_id) or public.has_platform_permission('platform.usage.read'));

create policy "Tenant reads own quota reservations" on public.usage_quota_reservations
  for select to authenticated
  using (public.has_tenant_permission(tenant_id, 'commercial.usage.view') or public.has_platform_permission('platform.usage.read'));

create policy "Tenant reads own usage credit accounts" on public.usage_credit_accounts
  for select to authenticated
  using (public.is_tenant_member(tenant_id) or public.has_platform_permission('platform.usage.read'));

create policy "Tenant reads own usage credit ledger" on public.usage_credit_ledger
  for select to authenticated
  using (
    exists (select 1 from public.usage_credit_accounts a where a.id = account_id and public.has_tenant_permission(a.tenant_id, 'commercial.usage.view'))
    or public.has_platform_permission('platform.usage.read')
  );

create policy "Tenant billing reads own invoices" on public.commercial_invoices
  for select to authenticated
  using (public.has_tenant_permission(tenant_id, 'billing.view') or public.has_platform_permission('platform.tenant.commercial.read'));

create policy "Tenant billing reads own invoice lines" on public.commercial_invoice_lines
  for select to authenticated
  using (
    exists (select 1 from public.commercial_invoices i where i.id = invoice_id and public.has_tenant_permission(i.tenant_id, 'billing.view'))
    or public.has_platform_permission('platform.tenant.commercial.read')
  );

create policy "Tenant billing reads own invoice payments" on public.commercial_invoice_payments
  for select to authenticated
  using (
    exists (select 1 from public.commercial_invoices i where i.id = invoice_id and public.has_tenant_permission(i.tenant_id, 'billing.view'))
    or public.has_platform_permission('platform.tenant.commercial.read')
  );

create policy "Tenant billing reads own adjustments" on public.billing_adjustments
  for select to authenticated
  using (public.has_tenant_permission(tenant_id, 'billing.view') or public.has_platform_permission('platform.tenant.commercial.read'));

create policy "Tenant reads own alert rules" on public.usage_alert_rules
  for select to authenticated
  using (tenant_id is null or public.is_tenant_member(tenant_id) or public.has_platform_permission('platform.usage.read'));

create policy "Platform staff reads approvals" on public.commercial_approvals
  for select to authenticated
  using (public.has_platform_permission('platform.pricing.publish') or public.has_platform_permission('platform.audit.read'));

create policy "Platform staff reads webhook inbox" on public.billing_webhook_inbox
  for select to authenticated
  using (public.has_platform_permission('platform.billing.adjust') or public.has_platform_permission('platform.audit.read'));

create policy "Platform and tenant billing read commercial audit" on public.commercial_audit_events
  for select to authenticated
  using (
    public.has_platform_permission('platform.audit.read')
    or (tenant_id is not null and public.has_tenant_permission(tenant_id, 'billing.view'))
  );

-- Internal-only tables (zero client policies = strict deny for anon/authenticated)
-- invoice_sequences and commercial_outbox_events have RLS enabled & forced with service_role/definer-only access.

-- ---------------------------------------------------------------------
-- 9. Commercial Audit Helper & Catalog / Pricing Studio RPCs
-- ---------------------------------------------------------------------
create or replace function public._write_commercial_audit(
  p_actor_scope text,
  p_tenant_id uuid,
  p_action_key text,
  p_entity_type text,
  p_entity_id text,
  p_reason text default null,
  p_before jsonb default null,
  p_after jsonb default null,
  p_approval_ref text default null
)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare _id bigint;
begin
  insert into public.commercial_audit_events (
    actor_user_id, actor_scope, tenant_id, action_key, entity_type, entity_id,
    reason, before_state, after_state, approval_reference
  )
  values (
    auth.uid(), p_actor_scope, p_tenant_id, p_action_key, p_entity_type, p_entity_id,
    p_reason, p_before, p_after, p_approval_ref
  )
  returning id into _id;
  return _id;
end $$;
revoke all on function public._write_commercial_audit(text, uuid, text, text, text, text, jsonb, jsonb, text) from public, anon, authenticated;
grant execute on function public._write_commercial_audit(text, uuid, text, text, text, text, jsonb, jsonb, text) to service_role;

-- Deterministic integer-paise rating helper for ALL 8 typed pricing models
create or replace function public._rate_quantity_minor(
  p_rate_card_id uuid,
  p_quantity numeric,
  p_cost_minor bigint default 0
)
returns bigint
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _rc public.pricing_rate_cards;
  _billable numeric;
  _total bigint := 0;
  _t record;
  _tier_units numeric;
  _matched_unit bigint := 0;
  _matched_flat bigint := 0;
  _pkgs numeric;
begin
  select * into _rc from public.pricing_rate_cards where id = p_rate_card_id;
  if not found then return 0; end if;
  _billable := greatest(0, coalesce(p_quantity, 0) - coalesce(_rc.included_quantity, 0));

  case _rc.pricing_model
    when 'flat' then
      _total := _rc.price_amount_minor;
      if _rc.overage_enabled and _billable > 0 and coalesce(_rc.overage_unit_amount_minor, 0) > 0 then
        _total := _total + round(_billable * _rc.overage_unit_amount_minor)::bigint;
      end if;

    when 'one_time' then
      _total := _rc.price_amount_minor;

    when 'per_seat' then
      _total := round(greatest(0, coalesce(p_quantity, 0) - coalesce(_rc.included_quantity, 0)) * _rc.price_amount_minor)::bigint;

    when 'per_unit' then
      _total := round(_billable * coalesce(_rc.overage_unit_amount_minor, _rc.price_amount_minor))::bigint;

    when 'package' then
      if _billable > 0 then
        _pkgs := ceil(_billable / _rc.package_size);
        _total := (_pkgs * _rc.package_price_minor)::bigint;
      end if;

    when 'cost_plus' then
      _total := round(coalesce(p_cost_minor, 0)::numeric * (10000 + coalesce(_rc.markup_basis_points, 0)) / 10000.0)::bigint;

    when 'tiered_graduated' then
      if _billable > 0 then
        for _t in
          select * from public.pricing_tiers
          where rate_card_id = _rc.id
          order by tier_number asc
        loop
          if _billable > _t.unit_from then
            _tier_units := least(_billable, coalesce(_t.unit_to, _billable)) - _t.unit_from;
            if _tier_units > 0 then
              _total := _total + _t.flat_amount_minor + round(_tier_units * _t.unit_amount_minor)::bigint;
            end if;
          end if;
        end loop;
      end if;

    when 'tiered_volume' then
      if _billable > 0 then
        select unit_amount_minor, flat_amount_minor
        into _matched_unit, _matched_flat
        from public.pricing_tiers
        where rate_card_id = _rc.id
          and _billable > unit_from
          and (unit_to is null or _billable <= unit_to)
        order by tier_number desc
        limit 1;

        if not found then
          select unit_amount_minor, flat_amount_minor
          into _matched_unit, _matched_flat
          from public.pricing_tiers
          where rate_card_id = _rc.id
          order by tier_number desc
          limit 1;
        end if;
        _total := coalesce(_matched_flat, 0) + round(_billable * coalesce(_matched_unit, 0))::bigint;
      end if;

    else
      raise exception 'Unsupported pricing model %', _rc.pricing_model;
  end case;

  return coalesce(_total, 0) + coalesce(_rc.setup_fee_minor, 0);
end $$;
revoke all on function public._rate_quantity_minor(uuid, numeric, bigint) from public, anon, authenticated;
grant execute on function public._rate_quantity_minor(uuid, numeric, bigint) to service_role;

-- Admin: Upsert Usage Meter
create or replace function public.admin_upsert_usage_meter(
  p_meter_key text,
  p_display_name text,
  p_event_name text,
  p_aggregation text,
  p_unit_key text,
  p_period_unit text default 'billing_period',
  p_description text default null,
  p_status text default 'active'
)
returns public.usage_meters
language plpgsql
security definer
set search_path = public
as $$
declare _row public.usage_meters;
begin
  if not public.has_platform_permission('platform.catalog.write') then
    raise exception 'Unauthorized: platform.catalog.write required' using errcode = '42501';
  end if;
  insert into public.usage_meters (meter_key, display_name, description, event_name, aggregation, unit_key, period_unit, status)
  values (trim(p_meter_key), trim(p_display_name), p_description, trim(p_event_name), p_aggregation, trim(p_unit_key), p_period_unit, p_status)
  on conflict (meter_key) do update set
    display_name = excluded.display_name,
    description = excluded.description,
    event_name = excluded.event_name,
    aggregation = excluded.aggregation,
    unit_key = excluded.unit_key,
    period_unit = excluded.period_unit,
    status = excluded.status,
    updated_at = now()
  returning * into _row;

  perform public._write_commercial_audit('platform', null, 'catalog.meter_upserted', 'usage_meters', _row.id::text, null, null, to_jsonb(_row));
  return _row;
end $$;
revoke all on function public.admin_upsert_usage_meter(text, text, text, text, text, text, text, text) from public, anon;
grant execute on function public.admin_upsert_usage_meter(text, text, text, text, text, text, text, text) to authenticated;

-- Admin: Upsert Commercial Feature
create or replace function public.admin_upsert_commercial_feature(
  p_feature_key text,
  p_module_key text,
  p_display_name text,
  p_entitlement_type text,
  p_unit_key text default null,
  p_meter_key text default null,
  p_is_billable boolean default true,
  p_description text default null,
  p_enforcement_ref text default null,
  p_status text default 'active'
)
returns public.commercial_features
language plpgsql
security definer
set search_path = public
as $$
declare
  _meter_id uuid := null;
  _row public.commercial_features;
begin
  if not public.has_platform_permission('platform.catalog.write') then
    raise exception 'Unauthorized: platform.catalog.write required' using errcode = '42501';
  end if;
  if p_meter_key is not null and length(trim(p_meter_key)) > 0 then
    select id into _meter_id from public.usage_meters where meter_key = trim(p_meter_key);
    if _meter_id is null then raise exception 'Usage meter % not found', p_meter_key using errcode = '22023'; end if;
  end if;

  insert into public.commercial_features (
    feature_key, module_key, display_name, description, entitlement_type,
    unit_key, meter_id, is_billable, backend_enforcement_ref, status
  )
  values (
    trim(p_feature_key), trim(p_module_key), trim(p_display_name), p_description, p_entitlement_type,
    p_unit_key, _meter_id, p_is_billable, p_enforcement_ref, p_status
  )
  on conflict (feature_key) do update set
    module_key = excluded.module_key,
    display_name = excluded.display_name,
    description = excluded.description,
    entitlement_type = excluded.entitlement_type,
    unit_key = excluded.unit_key,
    meter_id = excluded.meter_id,
    is_billable = excluded.is_billable,
    backend_enforcement_ref = excluded.backend_enforcement_ref,
    status = excluded.status,
    updated_at = now()
  returning * into _row;

  perform public._write_commercial_audit('platform', null, 'catalog.feature_upserted', 'commercial_features', _row.id::text, null, null, to_jsonb(_row));
  return _row;
end $$;
revoke all on function public.admin_upsert_commercial_feature(text, text, text, text, text, text, boolean, text, text, text) from public, anon;
grant execute on function public.admin_upsert_commercial_feature(text, text, text, text, text, text, boolean, text, text, text) to authenticated;

-- Admin: Create Product + Draft Version
create or replace function public.admin_create_pricing_product(
  p_product_key text,
  p_product_type text,
  p_display_name text,
  p_audience text default 'employer',
  p_description text default null,
  p_is_public boolean default false
)
returns public.pricing_products
language plpgsql
security definer
set search_path = public
as $$
declare _row public.pricing_products;
begin
  if not public.has_platform_permission('platform.catalog.write') then
    raise exception 'Unauthorized: platform.catalog.write required' using errcode = '42501';
  end if;
  insert into public.pricing_products (product_key, product_type, display_name, description, audience, is_public, status, created_by)
  values (trim(p_product_key), p_product_type, trim(p_display_name), p_description, p_audience, p_is_public, 'draft', auth.uid())
  returning * into _row;

  perform public._write_commercial_audit('platform', null, 'catalog.product_created', 'pricing_products', _row.id::text, null, null, to_jsonb(_row));
  return _row;
end $$;
revoke all on function public.admin_create_pricing_product(text, text, text, text, text, boolean) from public, anon;
grant execute on function public.admin_create_pricing_product(text, text, text, text, text, boolean) to authenticated;

create or replace function public.admin_create_product_version(
  p_product_id uuid,
  p_currency char(3) default 'INR',
  p_billing_interval text default 'month',
  p_interval_count int default 1,
  p_change_summary text default null
)
returns public.pricing_product_versions
language plpgsql
security definer
set search_path = public
as $$
declare
  _next_ver int;
  _row public.pricing_product_versions;
begin
  if not public.has_platform_permission('platform.pricing.write') then
    raise exception 'Unauthorized: platform.pricing.write required' using errcode = '42501';
  end if;
  select coalesce(max(version_number), 0) + 1 into _next_ver
  from public.pricing_product_versions where product_id = p_product_id;

  insert into public.pricing_product_versions (
    product_id, version_number, currency, billing_interval, interval_count, status, change_summary, created_by
  )
  values (
    p_product_id, _next_ver, upper(p_currency), p_billing_interval, p_interval_count, 'draft', p_change_summary, auth.uid()
  )
  returning * into _row;

  perform public._write_commercial_audit('platform', null, 'pricing.version_drafted', 'pricing_product_versions', _row.id::text, p_change_summary, null, to_jsonb(_row));
  return _row;
end $$;
revoke all on function public.admin_create_product_version(uuid, char, text, int, text) from public, anon;
grant execute on function public.admin_create_product_version(uuid, char, text, int, text) to authenticated;

-- Admin: Upsert Rate Card on Draft Version
create or replace function public.admin_upsert_rate_card(p_payload jsonb)
returns public.pricing_rate_cards
language plpgsql
security definer
set search_path = public
as $$
declare
  _ver_id uuid := (p_payload ->> 'product_version_id')::uuid;
  _feat_id uuid := nullif(p_payload ->> 'feature_id', '')::uuid;
  _row public.pricing_rate_cards;
begin
  if not public.has_platform_permission('platform.pricing.write') then
    raise exception 'Unauthorized: platform.pricing.write required' using errcode = '42501';
  end if;

  if _feat_id is null and p_payload ? 'feature_key' then
    select id into _feat_id from public.commercial_features where feature_key = p_payload ->> 'feature_key';
  end if;

  insert into public.pricing_rate_cards (
    product_version_id, feature_id, line_item_key, invoice_label, pricing_model,
    price_amount_minor, setup_fee_minor, unit_key, included_quantity, hard_limit_quantity,
    limit_policy, grace_quantity, overage_enabled, overage_unit_amount_minor,
    package_size, package_price_minor, markup_basis_points, reset_period,
    rollover_enabled, rollover_cap, proration_policy, sort_order, metadata
  )
  values (
    _ver_id,
    _feat_id,
    trim(p_payload ->> 'line_item_key'),
    trim(coalesce(p_payload ->> 'invoice_label', p_payload ->> 'line_item_key')),
    p_payload ->> 'pricing_model',
    coalesce((p_payload ->> 'price_amount_minor')::bigint, 0),
    coalesce((p_payload ->> 'setup_fee_minor')::bigint, 0),
    nullif(p_payload ->> 'unit_key', ''),
    coalesce((p_payload ->> 'included_quantity')::numeric, 0),
    nullif(p_payload ->> 'hard_limit_quantity', '')::numeric,
    coalesce(p_payload ->> 'limit_policy', 'hard_stop'),
    coalesce((p_payload ->> 'grace_quantity')::numeric, 0),
    coalesce((p_payload ->> 'overage_enabled')::boolean, false),
    nullif(p_payload ->> 'overage_unit_amount_minor', '')::bigint,
    nullif(p_payload ->> 'package_size', '')::numeric,
    nullif(p_payload ->> 'package_price_minor', '')::bigint,
    nullif(p_payload ->> 'markup_basis_points', '')::int,
    coalesce(p_payload ->> 'reset_period', 'billing_period'),
    coalesce((p_payload ->> 'rollover_enabled')::boolean, false),
    nullif(p_payload ->> 'rollover_cap', '')::numeric,
    coalesce(p_payload ->> 'proration_policy', 'none'),
    coalesce((p_payload ->> 'sort_order')::int, 0),
    coalesce(p_payload -> 'metadata', '{}'::jsonb)
  )
  on conflict (product_version_id, line_item_key) do update set
    feature_id = excluded.feature_id,
    invoice_label = excluded.invoice_label,
    pricing_model = excluded.pricing_model,
    price_amount_minor = excluded.price_amount_minor,
    setup_fee_minor = excluded.setup_fee_minor,
    unit_key = excluded.unit_key,
    included_quantity = excluded.included_quantity,
    hard_limit_quantity = excluded.hard_limit_quantity,
    limit_policy = excluded.limit_policy,
    grace_quantity = excluded.grace_quantity,
    overage_enabled = excluded.overage_enabled,
    overage_unit_amount_minor = excluded.overage_unit_amount_minor,
    package_size = excluded.package_size,
    package_price_minor = excluded.package_price_minor,
    markup_basis_points = excluded.markup_basis_points,
    reset_period = excluded.reset_period,
    rollover_enabled = excluded.rollover_enabled,
    rollover_cap = excluded.rollover_cap,
    proration_policy = excluded.proration_policy,
    sort_order = excluded.sort_order,
    metadata = excluded.metadata
  returning * into _row;

  return _row;
end $$;
revoke all on function public.admin_upsert_rate_card(jsonb) from public, anon;
grant execute on function public.admin_upsert_rate_card(jsonb) to authenticated;

-- Admin: Replace Tiers on a Rate Card (validates contiguity; trigger guards immutability)
create or replace function public.admin_replace_pricing_tiers(p_rate_card_id uuid, p_tiers jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _item jsonb;
  _idx int := 0;
  _prev_to numeric := 0;
  _from numeric;
  _to numeric;
begin
  if not public.has_platform_permission('platform.pricing.write') then
    raise exception 'Unauthorized: platform.pricing.write required' using errcode = '42501';
  end if;
  if jsonb_typeof(p_tiers) <> 'array' or jsonb_array_length(p_tiers) = 0 then
    raise exception 'At least one pricing tier is required' using errcode = '22023';
  end if;

  delete from public.pricing_tiers where rate_card_id = p_rate_card_id;

  for _item in select * from jsonb_array_elements(p_tiers) loop
    _idx := _idx + 1;
    _from := (_item ->> 'unit_from')::numeric;
    _to := nullif(_item ->> 'unit_to', '')::numeric;

    if _idx = 1 and _from <> 0 then
      raise exception 'First tier must start at unit_from = 0' using errcode = '22023';
    end if;
    if _idx > 1 and _prev_to is null then
      raise exception 'Only the final tier may have an open-ended unit_to (NULL)' using errcode = '22023';
    end if;
    if _idx > 1 and _from <> _prev_to then
      raise exception 'Tier gap or overlap detected at tier % (expected unit_from = %, got %)', _idx, _prev_to, _from using errcode = '22023';
    end if;

    insert into public.pricing_tiers (rate_card_id, tier_number, unit_from, unit_to, unit_amount_minor, flat_amount_minor)
    values (
      p_rate_card_id,
      _idx,
      _from,
      _to,
      coalesce((_item ->> 'unit_amount_minor')::bigint, 0),
      coalesce((_item ->> 'flat_amount_minor')::bigint, 0)
    );
    _prev_to := _to;
  end loop;

  return jsonb_build_object('rate_card_id', p_rate_card_id, 'tiers_saved', _idx);
end $$;
revoke all on function public.admin_replace_pricing_tiers(uuid, jsonb) from public, anon;
grant execute on function public.admin_replace_pricing_tiers(uuid, jsonb) to authenticated;

-- Admin: Validate Product Version Before Publication
create or replace function public.admin_validate_product_version(p_version_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _ver public.pricing_product_versions;
  _rc record;
  _errors text[] := '{}';
  _rc_count int := 0;
  _tier_count int;
  _prev_to numeric;
  _t record;
begin
  if not public.has_platform_permission('platform.pricing.validate') then
    raise exception 'Unauthorized: platform.pricing.validate required' using errcode = '42501';
  end if;

  select * into _ver from public.pricing_product_versions where id = p_version_id;
  if not found then
    return jsonb_build_object('valid', false, 'errors', jsonb_build_array('Product version not found'));
  end if;

  for _rc in
    select rc.*, f.entitlement_type, f.meter_id, f.status as feat_status, m.status as meter_status
    from public.pricing_rate_cards rc
    left join public.commercial_features f on f.id = rc.feature_id
    left join public.usage_meters m on m.id = f.meter_id
    where rc.product_version_id = p_version_id
    order by rc.sort_order, rc.created_at
  loop
    _rc_count := _rc_count + 1;
    if _rc.feature_id is not null and _rc.feat_status <> 'active' then
      _errors := array_append(_errors, format('Rate card %s references non-active feature', _rc.line_item_key));
    end if;
    if _rc.entitlement_type = 'metered' and (_rc.meter_id is null or _rc.meter_status <> 'active') then
      _errors := array_append(_errors, format('Rate card %s requires an active usage meter', _rc.line_item_key));
    end if;
    if _rc.pricing_model in ('tiered_graduated', 'tiered_volume') then
      select count(*) into _tier_count from public.pricing_tiers where rate_card_id = _rc.id;
      if _tier_count = 0 then
        _errors := array_append(_errors, format('Rate card %s (%s) has no tiers defined', _rc.line_item_key, _rc.pricing_model));
      else
        _prev_to := 0;
        for _t in select * from public.pricing_tiers where rate_card_id = _rc.id order by tier_number asc loop
          if _t.tier_number = 1 and _t.unit_from <> 0 then
            _errors := array_append(_errors, format('Rate card %s tier 1 must start at 0', _rc.line_item_key));
          elsif _t.tier_number > 1 and (_prev_to is null or _t.unit_from <> _prev_to) then
            _errors := array_append(_errors, format('Rate card %s has tier gap/overlap at tier %s', _rc.line_item_key, _t.tier_number));
          end if;
          _prev_to := _t.unit_to;
        end loop;
        if _prev_to is not null then
          _errors := array_append(_errors, format('Rate card %s final tier must be open-ended (unit_to IS NULL)', _rc.line_item_key));
        end if;
      end if;
    end if;
    if _rc.overage_enabled and _rc.pricing_model = 'flat' and _rc.overage_unit_amount_minor is null then
      _errors := array_append(_errors, format('Rate card %s enables overage on flat pricing without overage_unit_amount_minor', _rc.line_item_key));
    end if;
  end loop;

  if _rc_count = 0 then
    _errors := array_append(_errors, 'Product version must contain at least one rate card');
  end if;

  return jsonb_build_object(
    'valid', cardinality(_errors) = 0,
    'version_id', p_version_id,
    'rate_card_count', _rc_count,
    'errors', to_jsonb(_errors)
  );
end $$;
revoke all on function public.admin_validate_product_version(uuid) from public, anon;
grant execute on function public.admin_validate_product_version(uuid) to authenticated;

-- Admin: Deterministic Pricing Simulator (handles all 8 models + Indian GST)
create or replace function public.admin_simulate_product_version(
  p_version_id uuid,
  p_usage jsonb default '{}'::jsonb,
  p_seats numeric default 1,
  p_buyer_state text default 'Karnataka',
  p_discount_minor bigint default 0,
  p_costs jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _ver public.pricing_product_versions;
  _rc record;
  _qty numeric;
  _cost_minor bigint;
  _line_minor bigint;
  _lines jsonb := '[]'::jsonb;
  _subtotal bigint := 0;
  _disc bigint := greatest(0, coalesce(p_discount_minor, 0));
  _taxable bigint;
  _gst_rate numeric;
  _seller_state text;
  _tax_minor bigint;
  _cgst bigint := 0;
  _sgst bigint := 0;
  _igst bigint := 0;
begin
  if not public.has_platform_permission('platform.pricing.simulate') then
    raise exception 'Unauthorized: platform.pricing.simulate required' using errcode = '42501';
  end if;

  select * into _ver from public.pricing_product_versions where id = p_version_id;
  if not found then raise exception 'Product version not found' using errcode = 'P0002'; end if;

  for _rc in
    select rc.*, f.feature_key
    from public.pricing_rate_cards rc
    left join public.commercial_features f on f.id = rc.feature_id
    where rc.product_version_id = p_version_id
    order by rc.sort_order, rc.created_at
  loop
    if _rc.pricing_model = 'per_seat' then
      _qty := coalesce((p_usage ->> coalesce(_rc.feature_key, _rc.line_item_key))::numeric, p_seats, 1);
    elsif _rc.pricing_model in ('flat', 'one_time') then
      _qty := coalesce((p_usage ->> coalesce(_rc.feature_key, _rc.line_item_key))::numeric, 1);
    else
      _qty := coalesce((p_usage ->> coalesce(_rc.feature_key, _rc.line_item_key))::numeric, 0);
    end if;

    _cost_minor := coalesce((p_costs ->> coalesce(_rc.feature_key, _rc.line_item_key))::bigint, 0);
    _line_minor := public._rate_quantity_minor(_rc.id, _qty, _cost_minor);
    _subtotal := _subtotal + _line_minor;

    _lines := _lines || jsonb_build_array(jsonb_build_object(
      'rate_card_id', _rc.id,
      'line_item_key', _rc.line_item_key,
      'feature_key', _rc.feature_key,
      'invoice_label', _rc.invoice_label,
      'pricing_model', _rc.pricing_model,
      'included_quantity', _rc.included_quantity,
      'consumed_quantity', _qty,
      'billable_quantity', greatest(0, _qty - _rc.included_quantity),
      'limit_policy', _rc.limit_policy,
      'amount_minor', _line_minor
    ));
  end loop;

  _disc := least(_disc, _subtotal);
  _taxable := _subtotal - _disc;

  select coalesce((value #>> '{}')::numeric, 18) into _gst_rate from public.platform_settings where key = 'gst_rate';
  select coalesce(value #>> '{}', 'Karnataka') into _seller_state from public.platform_settings where key = 'seller_state';
  _gst_rate := coalesce(_gst_rate, 18);
  _tax_minor := round(_taxable::numeric * _gst_rate / 100.0)::bigint;

  if p_buyer_state is not null and lower(trim(p_buyer_state)) = lower(trim(_seller_state)) then
    _cgst := _tax_minor / 2;
    _sgst := _tax_minor - _cgst;
  else
    _igst := _tax_minor;
  end if;

  return jsonb_build_object(
    'is_estimate', true,
    'version_id', _ver.id,
    'currency', trim(_ver.currency),
    'billing_interval', _ver.billing_interval,
    'subtotal_minor', _subtotal,
    'discount_minor', _disc,
    'taxable_minor', _taxable,
    'gst_rate', _gst_rate,
    'cgst_minor', _cgst,
    'sgst_minor', _sgst,
    'igst_minor', _igst,
    'tax_minor', _tax_minor,
    'total_minor', _taxable + _tax_minor,
    'lines', _lines
  );
end $$;
revoke all on function public.admin_simulate_product_version(uuid, jsonb, numeric, text, bigint, jsonb) from public, anon;
grant execute on function public.admin_simulate_product_version(uuid, jsonb, numeric, text, bigint, jsonb) to authenticated;

-- Dual-Person Approval Workflow RPCs
create or replace function public.admin_request_commercial_approval(
  p_approval_type text,
  p_target_type text,
  p_target_id text,
  p_reason text,
  p_snapshot jsonb,
  p_tenant_id uuid default null,
  p_idempotency_key text default null
)
returns public.commercial_approvals
language plpgsql
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _key text := coalesce(nullif(trim(p_idempotency_key), ''), gen_random_uuid()::text);
  _row public.commercial_approvals;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  if not (public.has_platform_permission('platform.pricing.write') or public.has_platform_permission('platform.billing.adjust')) then
    raise exception 'Unauthorized to request commercial approval' using errcode = '42501';
  end if;

  select * into _row from public.commercial_approvals where idempotency_key = _key;
  if found then return _row; end if;

  insert into public.commercial_approvals (
    tenant_id, approval_type, target_type, target_id, status,
    requested_by, reason, request_snapshot, idempotency_key
  )
  values (
    p_tenant_id, p_approval_type, p_target_type, p_target_id, 'pending',
    _uid, trim(p_reason), coalesce(p_snapshot, '{}'::jsonb), _key
  )
  returning * into _row;

  perform public._write_commercial_audit('platform', p_tenant_id, 'approval.requested', 'commercial_approvals', _row.id::text, p_reason, null, to_jsonb(_row));
  return _row;
end $$;
revoke all on function public.admin_request_commercial_approval(text, text, text, text, jsonb, uuid, text) from public, anon;
grant execute on function public.admin_request_commercial_approval(text, text, text, text, jsonb, uuid, text) to authenticated;

create or replace function public.admin_decide_commercial_approval(
  p_approval_id uuid,
  p_approve boolean,
  p_notes text default null
)
returns public.commercial_approvals
language plpgsql
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _row public.commercial_approvals;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  if not public.has_platform_permission('platform.pricing.publish') then
    raise exception 'Unauthorized: platform.pricing.publish required to decide approvals' using errcode = '42501';
  end if;

  select * into _row from public.commercial_approvals where id = p_approval_id for update;
  if not found then raise exception 'Approval request not found' using errcode = 'P0002'; end if;
  if _row.status <> 'pending' then
    raise exception 'Approval request is already %', _row.status using errcode = '22023';
  end if;
  if _row.requested_by = _uid then
    raise exception 'Dual-control violation: requester cannot approve their own commercial change' using errcode = '42501';
  end if;

  update public.commercial_approvals
  set
    status = case when p_approve then 'approved' else 'rejected' end,
    decided_by = _uid,
    decision_notes = p_notes,
    decided_at = now()
  where id = p_approval_id
  returning * into _row;

  perform public._write_commercial_audit(
    'platform', _row.tenant_id,
    case when p_approve then 'approval.approved' else 'approval.rejected' end,
    'commercial_approvals', _row.id::text, p_notes, null, to_jsonb(_row), _row.id::text
  );
  return _row;
end $$;
revoke all on function public.admin_decide_commercial_approval(uuid, boolean, text) from public, anon;
grant execute on function public.admin_decide_commercial_approval(uuid, boolean, text) to authenticated;

-- Admin: Publish Product Version (Validates, freezes, audits, emits outbox)
create or replace function public.admin_publish_product_version(
  p_version_id uuid,
  p_approval_id uuid default null,
  p_effective_from timestamptz default null
)
returns public.pricing_product_versions
language plpgsql
security definer
set search_path = public
as $$
declare
  _ver public.pricing_product_versions;
  _val jsonb;
  _appr public.commercial_approvals;
begin
  if not public.has_platform_permission('platform.pricing.publish') then
    raise exception 'Unauthorized: platform.pricing.publish required' using errcode = '42501';
  end if;

  select * into _ver from public.pricing_product_versions where id = p_version_id for update;
  if not found then raise exception 'Product version not found' using errcode = 'P0002'; end if;
  if _ver.status <> 'draft' and _ver.status <> 'scheduled' then
    raise exception 'Only draft or scheduled product versions can be published (current: %)', _ver.status using errcode = '22023';
  end if;

  _val := public.admin_validate_product_version(p_version_id);
  if not coalesce((_val ->> 'valid')::boolean, false) then
    raise exception 'Product version failed validation: %', (_val ->> 'errors') using errcode = '22023';
  end if;

  if p_approval_id is not null then
    select * into _appr from public.commercial_approvals where id = p_approval_id;
    if not found or _appr.status <> 'approved' or _appr.approval_type <> 'price_publish' or _appr.target_id <> p_version_id::text then
      raise exception 'A valid approved price_publish dual-control approval record is required for version %', p_version_id using errcode = '42501';
    end if;
  end if;

  update public.pricing_product_versions
  set
    status = 'published',
    effective_from = coalesce(p_effective_from, effective_from, now()),
    approved_by = coalesce(_appr.decided_by, auth.uid()),
    published_at = now()
  where id = p_version_id
  returning * into _ver;

  update public.pricing_products
  set status = 'active', updated_at = now()
  where id = _ver.product_id and status = 'draft';

  insert into public.commercial_outbox_events (aggregate_type, aggregate_id, event_type, payload, idempotency_key)
  values (
    'pricing_product_version', _ver.id::text, 'catalog.version_published',
    jsonb_build_object('product_id', _ver.product_id, 'version_id', _ver.id, 'version_number', _ver.version_number),
    'publish:' || _ver.id::text
  )
  on conflict (idempotency_key) do nothing;

  perform public._write_commercial_audit(
    'platform', null, 'pricing.version_published', 'pricing_product_versions', _ver.id::text,
    _ver.change_summary, null, to_jsonb(_ver), p_approval_id::text
  );

  return _ver;
end $$;
revoke all on function public.admin_publish_product_version(uuid, uuid, timestamptz) from public, anon;
grant execute on function public.admin_publish_product_version(uuid, uuid, timestamptz) to authenticated;

-- Public / Employer Read of Published Catalog
create or replace function public.get_published_catalog(p_audience text default 'employer')
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'product_id', p.id,
      'product_key', p.product_key,
      'product_type', p.product_type,
      'display_name', p.display_name,
      'description', p.description,
      'audience', p.audience,
      'version_id', v.id,
      'version_number', v.version_number,
      'currency', trim(v.currency),
      'billing_interval', v.billing_interval,
      'interval_count', v.interval_count,
      'published_at', v.published_at,
      'rate_cards', coalesce((
        select jsonb_agg(
          jsonb_build_object(
            'id', rc.id,
            'line_item_key', rc.line_item_key,
            'invoice_label', rc.invoice_label,
            'feature_key', f.feature_key,
            'pricing_model', rc.pricing_model,
            'price_amount_minor', rc.price_amount_minor,
            'setup_fee_minor', rc.setup_fee_minor,
            'unit_key', rc.unit_key,
            'included_quantity', rc.included_quantity,
            'hard_limit_quantity', rc.hard_limit_quantity,
            'limit_policy', rc.limit_policy,
            'overage_enabled', rc.overage_enabled,
            'overage_unit_amount_minor', rc.overage_unit_amount_minor,
            'package_size', rc.package_size,
            'package_price_minor', rc.package_price_minor,
            'tiers', coalesce((
              select jsonb_agg(jsonb_build_object(
                'tier_number', t.tier_number,
                'unit_from', t.unit_from,
                'unit_to', t.unit_to,
                'unit_amount_minor', t.unit_amount_minor,
                'flat_amount_minor', t.flat_amount_minor
              ) order by t.tier_number)
              from public.pricing_tiers t where t.rate_card_id = rc.id
            ), '[]'::jsonb)
          ) order by rc.sort_order, rc.created_at
        )
        from public.pricing_rate_cards rc
        left join public.commercial_features f on f.id = rc.feature_id
        where rc.product_version_id = v.id
      ), '[]'::jsonb)
    ) order by p.product_type, p.display_name
  ), '[]'::jsonb)
  from public.pricing_products p
  join lateral (
    select * from public.pricing_product_versions v2
    where v2.product_id = p.id and v2.status = 'published'
    order by v2.version_number desc
    limit 1
  ) v on true
  where p.status = 'active'
    and p.is_public = true
    and (p_audience = 'all' or p.audience in (p_audience, 'all'))
$$;
revoke all on function public.get_published_catalog(text) from public;
grant execute on function public.get_published_catalog(text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 10. Seed Core Meters, Features & DRAFT-Only Product Definitions
--     (NO invented final commercial prices: all draft versions start at 0)
-- ---------------------------------------------------------------------
insert into public.usage_meters (meter_key, display_name, description, event_name, aggregation, unit_key, period_unit, status) values
  ('active_billable_seats',     'Active Licensed Seats',        'Peak active billable organization seats in billing period',      'tenant.member.activated',      'max',      'seat',     'billing_period', 'active'),
  ('concurrent_active_jobs',    'Concurrent Active Jobs',       'Peak active public employer job slots',                          'recruitment.job.activated',    'max',      'job_slot', 'billing_period', 'active'),
  ('unverified_unlock_count',   'Unverified Profile Unlocks',   'Authorized reveals of unverified candidate profiles',              'candidate.profile.unlocked',   'count',    'unlock',   'billing_period', 'active'),
  ('verified_unlock_count',     'Verified Profile Unlocks',     'Authorized reveals of verified candidate profiles + scores',       'candidate.verified.unlocked',  'count',    'unlock',   'billing_period', 'active'),
  ('cir_unlock_count',          'CIR Report Unlocks',           'Verified Career Intelligence Report unlocks/downloads',            'cir.report.unlocked',          'count',    'unlock',   'billing_period', 'active'),
  ('valid_assessment_attempts', 'Billable Assessment Attempts', 'Submitted/graded candidate assessment attempts',                   'assessment.attempt.billable',  'count',    'attempt',  'billing_period', 'active'),
  ('ai_interview_duration_min', 'AI Interview Minutes',         'Server-measured AI interview duration in billable minutes',        'ai.interview.completed',       'duration', 'minute',   'billing_period', 'active'),
  ('ai_shortlist_count',        'AI Shortlisting Runs',         'AI-ranked applicant shortlist executions',                         'ai.shortlist.completed',       'count',    'run',      'billing_period', 'active'),
  ('job_spotlight_days',        'Job Spotlight Days',           'Featured or sponsored job listing boost days',                     'recruitment.job.promoted',     'sum',      'day',      'billing_period', 'active'),
  ('active_verified_domains',   'Verified Custom Domains',      'Active verified white-label custom domains',                       'tenant.domain.activated',      'last',     'domain',   'billing_period', 'active'),
  ('billable_api_requests',     'Billable API Requests',        'Metered partner API calls',                                      'api.request.billable',         'sum',      'request',  'billing_period', 'active'),
  ('storage_gib_day',           'Storage Footprint (GiB-day)',  'Periodic tenant object storage usage snapshot',                    'storage.usage.snapshot',       'last',     'gib_day',  'billing_period', 'active')
on conflict (meter_key) do nothing;

insert into public.commercial_features (
  feature_key, module_key, display_name, description, entitlement_type, unit_key, meter_id, is_billable, backend_enforcement_ref, status
)
select v.fk, v.mk, v.dn, v.ds, v.et, v.uk, m.id, v.ib, v.er, 'active'
from (values
  ('tenant.member_seats',                  'organization', 'Licensed Team Seats',           'Active organization member seats',                 'quantity', 'seat',     'active_billable_seats',     true,  'invite_team_member'),
  ('recruitment.active_jobs',              'recruitment',  'Active Job Postings',           'Concurrent live employer job listings',            'quantity', 'job_slot', 'concurrent_active_jobs',    true,  'publish_job'),
  ('candidate.unverified_profile_unlocks', 'talent_pool',  'Unverified Profile Unlocks',    'Contact reveal for unverified candidate profiles', 'metered',  'unlock',   'unverified_unlock_count',   true,  'purchase_talent_package'),
  ('candidate.verified_profile_unlocks',   'talent_pool',  'Verified Profile Unlocks',      'Full verified profile + score + contact reveal',   'metered',  'unlock',   'verified_unlock_count',     true,  'purchase_talent_package'),
  ('cir.report_unlocks',                   'cir',          'CIR Report Unlocks',            'Verified Career Intelligence Report access',       'metered',  'unlock',   'cir_unlock_count',          true,  'get_candidate_cir_report'),
  ('assessment.billable_attempts',         'assessments',  'Custom Assessment Attempts',    'Proctored role-specific assessment completions',   'metered',  'attempt',  'valid_assessment_attempts', true,  'start_assessment_attempt'),
  ('ai.interview_minutes',                 'ai_hub',       'AI Interview Minutes',          'Automated AI interviewer session duration',        'metered',  'minute',   'ai_interview_duration_min', true,  'ai_interview_sessions'),
  ('ai.shortlisting_runs',                 'ai_hub',       'AI Candidate Shortlisting',     'Automated AI ranking over applicant pipeline',     'metered',  'run',      'ai_shortlist_count',        true,  'purchase_service'),
  ('recruitment.job_spotlight_days',       'recruitment',  'Job Spotlight & Sponsored Days','Featured & sponsored job placement duration',      'metered',  'day',      'job_spotlight_days',        true,  'promote_job'),
  ('custom_domain.count',                  'whitelabel',   'Custom Domains',                'Verified white-label portal custom domains',       'quantity', 'domain',   'active_verified_domains',   true,  'tenant_organizations'),
  ('enterprise.sso',                       'security',     'Enterprise SSO / SAML',         'SAML / OIDC Single Sign-On integration',           'boolean',  null,       null,                        true,  'tenant_organizations'),
  ('brand.custom_portal',                  'whitelabel',   'White-Label Career Portal',     'Custom brand theme & candidate portal surface',    'boolean',  null,       null,                        true,  'tenant_organizations')
) as v(fk, mk, dn, ds, et, uk, mk_meter, ib, er)
left join public.usage_meters m on m.meter_key = v.mk_meter
on conflict (feature_key) do nothing;

-- Seed DRAFT products & DRAFT v1 versions (placeholder 0 prices until Finance approves & publishes)
insert into public.pricing_products (product_key, product_type, display_name, description, audience, is_public, status) values
  ('employer_free',              'plan',        'Employer Free Workspace',         'Draft starter workspace plan — configure quotas before publishing',          'employer', true,  'draft'),
  ('employer_growth',            'plan',        'Employer Growth Plan',            'Draft multi-seat recurring plan — set final INR price before publishing',    'employer', true,  'draft'),
  ('employer_cpvpv',             'plan',        'Employer CPVPV Subscription',     'Draft Cost-Per-Verified-Profile-View subscription — awaiting price signoff', 'employer', true,  'draft'),
  ('employer_enterprise',        'plan',        'Employer Enterprise Plan',        'Draft enterprise plan with SSO, white-label & negotiated contracts',         'employer', false, 'draft'),
  ('addon_job_pack_5',           'credit_pack', 'Job Posting Pack (5 Slots)',      'Draft add-on pack for additional active job postings',                       'employer', true,  'draft'),
  ('pack_verified_profiles',     'credit_pack', 'Verified Profile Access Pack',    'Draft prepaid verified profile & CIR unlock credits',                        'employer', true,  'draft'),
  ('sku_unverified_profile',     'one_time',    'Single Unverified Profile Unlock','Draft pay-per-use unverified candidate profile unlock',                      'employer', true,  'draft'),
  ('addon_custom_assessments',   'addon',       'Custom Role Assessments',         'Draft tiered volume pricing for custom role assessments',                    'employer', true,  'draft'),
  ('addon_job_spotlight',        'one_time',    'Job Spotlight Boost (7 Days)',    'Draft featured/sponsored job search placement',                              'employer', true,  'draft'),
  ('addon_ai_shortlisting',      'one_time',    'AI Candidate Shortlisting',       'Draft AI applicant ranking add-on',                                          'employer', true,  'draft')
on conflict (product_key) do nothing;

insert into public.pricing_product_versions (product_id, version_number, currency, billing_interval, status, change_summary)
select p.id, 1, 'INR',
  case when p.product_type in ('one_time', 'credit_pack') then 'one_time' else 'month' end,
  'draft',
  'Provisional draft v1 — placeholder prices (0 paise) awaiting Finance sign-off'
from public.pricing_products p
where not exists (
  select 1 from public.pricing_product_versions v where v.product_id = p.id and v.version_number = 1
);

-- Seed default global usage alert thresholds (50%, 80%, 90%, 100%)
insert into public.usage_alert_rules (tenant_id, feature_id, threshold_percent, alert_type, channels)
select null, null, pct, case when pct >= 100 then 'hard_limit' else 'usage_percent' end, '["in_app","email"]'::jsonb
from unnest(array[50.00, 80.00, 90.00, 100.00]) as pct
where not exists (select 1 from public.usage_alert_rules where tenant_id is null and feature_id is null and threshold_percent = pct);
