import { supabase } from "@/integrations/supabase/client";
import type { LimitPolicy, PricingModel, PricingTierInput } from "./pricingCalculator";

// eslint-disable-next-line @typescript-eslint/no-explicit-any
const rpcClient = supabase as any;

export interface UsageMeterRow {
  id: string;
  meter_key: string;
  display_name: string;
  description: string | null;
  event_name: string;
  aggregation: "sum" | "count" | "max" | "last" | "unique_count" | "duration";
  unit_key: string;
  period_unit: string;
  status: string;
}

export interface CommercialFeatureRow {
  id: string;
  feature_key: string;
  module_key: string;
  display_name: string;
  description: string | null;
  entitlement_type: "boolean" | "static" | "metered" | "quantity";
  unit_key: string | null;
  meter_id: string | null;
  meter_key?: string | null;
  is_billable: boolean;
  backend_enforcement_ref: string | null;
  status: string;
}

export interface PricingProductRow {
  id: string;
  product_key: string;
  product_type: "plan" | "addon" | "one_time" | "credit_pack" | "service";
  display_name: string;
  description: string | null;
  audience: "candidate" | "employer" | "platform" | "all";
  is_public: boolean;
  status: "draft" | "active" | "archived";
  created_at: string;
}

export interface PricingProductVersionRow {
  id: string;
  product_id: string;
  version_number: number;
  currency: string;
  billing_interval: "one_time" | "day" | "week" | "month" | "year" | "custom";
  interval_count: number;
  status: "draft" | "scheduled" | "published" | "archived";
  sac_code?: string;
  change_summary: string | null;
  published_at: string | null;
  created_at: string;
}

export interface PricingRateCardRow {
  id: string;
  product_version_id: string;
  feature_id: string | null;
  line_item_key: string;
  invoice_label: string;
  pricing_model: PricingModel;
  price_amount_minor: number;
  setup_fee_minor: number;
  unit_key: string | null;
  included_quantity: number;
  hard_limit_quantity: number | null;
  limit_policy: LimitPolicy;
  grace_quantity: number;
  overage_enabled: boolean;
  overage_unit_amount_minor: number | null;
  package_size: number | null;
  package_price_minor: number | null;
  markup_basis_points: number | null;
  reset_period: string;
  sort_order: number;
}

export interface CommercialSubscriptionSummary {
  id: string;
  tenant_id: string;
  tenant_name: string;
  product_name: string;
  version_number: number;
  provider: string;
  status: string;
}

export interface CommercialApprovalSummary {
  id: string;
  approval_type: string;
  target_type: string;
  reason: string | null;
  status: string;
}

export interface CommercialInvoiceSummary {
  id: string;
  invoice_number: string;
  financial_year: string;
  status: string;
  currency: string;
  tax_minor: number;
  total_minor: number;
}

export interface CommercialAuditSummary {
  id: string;
  action_key: string;
  entity_type: string;
  reason: string | null;
  created_at: string;
}

export interface PublishedCatalogItem {
  version_id: string;
  product_id: string;
  product_key: string;
  display_name: string;
  description: string | null;
  product_type: string;
  audience: string;
  version_number: number;
  billing_interval: string;
  currency: string;
  rate_cards?: Array<{
    id: string;
    line_item_key: string;
    invoice_label: string;
    feature_key?: string | null;
    pricing_model: PricingModel;
    price_amount_minor: number;
    setup_fee_minor?: number;
    unit_key?: string | null;
    included_quantity?: number;
    package_size?: number | null;
    package_price_minor?: number | null;
    overage_unit_amount_minor?: number | null;
  }>;
}

export interface CommercialControlSnapshot {
  meters: UsageMeterRow[];
  features: CommercialFeatureRow[];
  products: PricingProductRow[];
  versions: PricingProductVersionRow[];
  rate_cards: PricingRateCardRow[];
  tiers: Array<PricingTierInput & { id: string; rate_card_id: string }>;
  subscriptions: CommercialSubscriptionSummary[];
  contracts: Array<Record<string, unknown>>;
  approvals: CommercialApprovalSummary[];
  invoices: CommercialInvoiceSummary[];
  webhooks: Array<Record<string, unknown>>;
  audit_events: CommercialAuditSummary[];
  tenants: Array<{ id: string; name: string; slug: string; plan: string; is_active: boolean }>;
}

export interface TenantEntitlementResult {
  allowed: boolean;
  reason: string;
  source: string;
  tenant_id: string;
  feature_key: string;
  display_name?: string;
  module_key?: string;
  entitlement_type: string;
  unit_key: string;
  limit_policy: LimitPolicy;
  included_quantity: number;
  hard_limit_quantity: number | null;
  grace_quantity: number;
  credit_balance: number;
  used_quantity: number;
  reserved_quantity: number;
  overage_quantity: number;
  remaining_quantity: number | null;
  period_start: string;
  period_end: string;
}

export interface TenantCommercialOverview {
  tenant_id: string;
  billing_profile: {
    tenant_id: string;
    name: string;
    slug: string;
    plan: string;
    gstin: string | null;
    billing_state: string | null;
    official_email: string | null;
    custom_domain: string | null;
  };
  subscription: {
    id: string;
    status: string;
    currency: string;
    billing_interval: string;
    current_period_start: string;
    current_period_end: string;
    cancel_at_period_end: boolean;
    product_key: string;
    product_name: string;
    version_number: number;
    provider: string;
  } | null;
  quotas: TenantEntitlementResult[];
  recent_events: Array<{
    id: string;
    event_name: string;
    feature_key: string;
    quantity: number;
    unit_key: string;
    occurred_at: string;
    source_service: string;
    event_status: string;
  }>;
  invoices: Array<{
    id: string;
    invoice_number: string;
    financial_year: string;
    status: string;
    currency: string;
    subtotal_minor: number;
    discount_minor: number;
    taxable_minor: number;
    gst_rate: number;
    cgst_minor: number;
    sgst_minor: number;
    igst_minor: number;
    tax_minor: number;
    total_minor: number;
    amount_paid_minor: number;
    amount_due_minor: number;
    period_start: string | null;
    period_end: string | null;
    finalized_at: string | null;
    due_at: string | null;
    pdf_path: string | null;
    lines: Array<{
      id: string;
      description: string;
      line_type: string;
      quantity: number;
      unit_key: string | null;
      unit_amount_minor: number;
      subtotal_minor: number;
      total_minor: number;
    }>;
  }>;
  wallet: {
    wallet_id?: string;
    balance_inr: number;
    currency: string;
  };
}

export async function fetchCommercialControlSnapshot(): Promise<CommercialControlSnapshot | null> {
  try {
    const { data, error } = await rpcClient.rpc("admin_get_commercial_control_snapshot");
    if (error || !data) return null;
    return data as CommercialControlSnapshot;
  } catch {
    return null;
  }
}

export async function fetchPublishedCatalog(
  audience: "employer" | "candidate" | "all" = "employer"
): Promise<PublishedCatalogItem[]> {
  const { data, error } = await rpcClient.rpc("get_published_catalog", { p_audience: audience });
  if (error) return [];
  return Array.isArray(data) ? (data as PublishedCatalogItem[]) : [];
}

export async function upsertUsageMeter(params: {
  meter_key: string;
  display_name: string;
  event_name: string;
  aggregation: UsageMeterRow["aggregation"];
  unit_key: string;
  period_unit?: string;
  description?: string;
  status?: string;
}) {
  const { data, error } = await rpcClient.rpc("admin_upsert_usage_meter", {
    p_meter_key: params.meter_key,
    p_display_name: params.display_name,
    p_event_name: params.event_name,
    p_aggregation: params.aggregation,
    p_unit_key: params.unit_key,
    p_period_unit: params.period_unit ?? "billing_period",
    p_description: params.description ?? null,
    p_status: params.status ?? "active",
  });
  if (error) throw error;
  return data;
}

export async function upsertCommercialFeature(params: {
  feature_key: string;
  module_key: string;
  display_name: string;
  entitlement_type: CommercialFeatureRow["entitlement_type"];
  unit_key?: string;
  meter_key?: string;
  is_billable?: boolean;
  description?: string;
  enforcement_ref?: string;
}) {
  const { data, error } = await rpcClient.rpc("admin_upsert_commercial_feature", {
    p_feature_key: params.feature_key,
    p_module_key: params.module_key,
    p_display_name: params.display_name,
    p_entitlement_type: params.entitlement_type,
    p_unit_key: params.unit_key ?? null,
    p_meter_key: params.meter_key ?? null,
    p_is_billable: params.is_billable ?? true,
    p_description: params.description ?? null,
    p_enforcement_ref: params.enforcement_ref ?? null,
    p_status: "active",
  });
  if (error) throw error;
  return data;
}

export async function createPricingProduct(params: {
  product_key: string;
  product_type: PricingProductRow["product_type"];
  display_name: string;
  audience?: PricingProductRow["audience"];
  description?: string;
  is_public?: boolean;
}) {
  const { data, error } = await rpcClient.rpc("admin_create_pricing_product", {
    p_product_key: params.product_key,
    p_product_type: params.product_type,
    p_display_name: params.display_name,
    p_audience: params.audience ?? "employer",
    p_description: params.description ?? null,
    p_is_public: params.is_public ?? true,
  });
  if (error) throw error;
  return data as PricingProductRow;
}

export async function createProductVersion(params: {
  product_id: string;
  currency?: string;
  billing_interval?: string;
  interval_count?: number;
  change_summary?: string;
}) {
  const { data, error } = await rpcClient.rpc("admin_create_product_version", {
    p_product_id: params.product_id,
    p_currency: params.currency ?? "INR",
    p_billing_interval: params.billing_interval ?? "month",
    p_interval_count: params.interval_count ?? 1,
    p_change_summary: params.change_summary ?? null,
  });
  if (error) throw error;
  return data as PricingProductVersionRow;
}

export async function upsertRateCard(payload: Record<string, unknown>) {
  const { data, error } = await rpcClient.rpc("admin_upsert_rate_card", { p_payload: payload });
  if (error) throw error;
  return data as PricingRateCardRow;
}

export async function replacePricingTiers(rateCardId: string, tiers: PricingTierInput[]) {
  const { data, error } = await rpcClient.rpc("admin_replace_pricing_tiers", {
    p_rate_card_id: rateCardId,
    p_tiers: tiers,
  });
  if (error) throw error;
  return data;
}

export async function validateProductVersion(versionId: string) {
  const { data, error } = await rpcClient.rpc("admin_validate_product_version", {
    p_version_id: versionId,
  });
  if (error) throw error;
  return data as { valid: boolean; errors: string[]; rate_card_count: number };
}

export async function simulateProductVersionServer(params: {
  versionId: string;
  usage?: Record<string, number>;
  seats?: number;
  buyerState?: string;
  discountMinor?: number;
  costs?: Record<string, number>;
}) {
  const { data, error } = await rpcClient.rpc("admin_simulate_product_version", {
    p_version_id: params.versionId,
    p_usage: params.usage ?? {},
    p_seats: params.seats ?? 1,
    p_buyer_state: params.buyerState ?? "Karnataka",
    p_discount_minor: params.discountMinor ?? 0,
    p_costs: params.costs ?? {},
  });
  if (error) throw error;
  return data;
}

export async function publishProductVersion(versionId: string, approvalId?: string | null) {
  const { data, error } = await rpcClient.rpc("admin_publish_product_version", {
    p_version_id: versionId,
    p_approval_id: approvalId ?? null,
  });
  if (error) throw error;
  return data as PricingProductVersionRow;
}

export async function requestCommercialApproval(params: {
  approvalType: string;
  targetType: string;
  targetId: string;
  reason: string;
  snapshot?: Record<string, unknown>;
  tenantId?: string | null;
}) {
  const { data, error } = await rpcClient.rpc("admin_request_commercial_approval", {
    p_approval_type: params.approvalType,
    p_target_type: params.targetType,
    p_target_id: params.targetId,
    p_reason: params.reason,
    p_snapshot: params.snapshot ?? {},
    p_tenant_id: params.tenantId ?? null,
  });
  if (error) throw error;
  return data;
}

export async function decideCommercialApproval(approvalId: string, approve: boolean, notes?: string) {
  const { data, error } = await rpcClient.rpc("admin_decide_commercial_approval", {
    p_approval_id: approvalId,
    p_approve: approve,
    p_notes: notes ?? null,
  });
  if (error) throw error;
  return data;
}

export async function inspectTenantEntitlement(tenantId: string, featureKey: string) {
  const { data, error } = await rpcClient.rpc("resolve_tenant_entitlement", {
    p_tenant_id: tenantId,
    p_feature_key: featureKey,
  });
  if (error) throw error;
  return data as TenantEntitlementResult;
}

export async function grantTenantUsageCredits(params: {
  tenantId: string;
  featureKey: string;
  quantity: number;
  reason: string;
  expiresAt?: string | null;
}) {
  const { data, error } = await rpcClient.rpc("admin_grant_usage_credits", {
    p_tenant_id: params.tenantId,
    p_feature_key: params.featureKey,
    p_quantity: params.quantity,
    p_reason: params.reason,
    p_source_type: "admin_grant",
    p_expires_at: params.expiresAt ?? null,
  });
  if (error) throw error;
  return data;
}

export async function createTenantOverride(params: {
  tenantId: string;
  featureKey: string;
  enabled?: boolean | null;
  limitQuantity?: number | null;
  limitPolicy?: LimitPolicy | null;
  reason: string;
  ticketReference?: string | null;
  expiresAt?: string | null;
}) {
  const { data, error } = await rpcClient.rpc("admin_create_tenant_feature_override", {
    p_tenant_id: params.tenantId,
    p_feature_key: params.featureKey,
    p_enabled: params.enabled ?? null,
    p_limit_quantity: params.limitQuantity ?? null,
    p_limit_policy: params.limitPolicy ?? null,
    p_reason: params.reason,
    p_ticket_reference: params.ticketReference ?? null,
    p_expires_at: params.expiresAt ?? null,
  });
  if (error) throw error;
  return data;
}

export async function fetchTenantCommercialOverview(tenantId?: string | null): Promise<TenantCommercialOverview | null> {
  try {
    const { data, error } = await rpcClient.rpc("get_tenant_commercial_overview", {
      p_tenant_id: tenantId ?? null,
    });
    if (error || !data) return null;
    return data as TenantCommercialOverview;
  } catch {
    return null;
  }
}

export async function downloadCommercialInvoice(invoiceId: string) {
  const { data, error } = await supabase.functions.invoke("invoice-pdf", {
    body: { invoiceId },
  });
  if (error || data?.error) {
    throw new Error(data?.error ?? error?.message ?? "Could not render invoice");
  }
  return data as { invoiceNumber: string; signedUrl: string | null; html: string };
}

export async function createCommercialSubscription(params: {
  tenantId: string;
  productVersionId: string;
  provider?: "internal" | "razorpay" | "stripe" | "wallet" | "manual";
}) {
  const { data, error } = await rpcClient.rpc("create_commercial_subscription", {
    p_tenant_id: params.tenantId,
    p_product_version_id: params.productVersionId,
    p_provider: params.provider ?? "razorpay",
  });
  if (error) throw error;
  return data as { id: string; status: string };
}

export async function createCommercialCheckoutOrder(params: {
  invoiceId: string;
  gateway?: "razorpay" | "stripe" | "wallet";
  idempotencyKey?: string;
}) {
  const { data, error } = await rpcClient.rpc("create_commercial_checkout_order", {
    p_invoice_id: params.invoiceId,
    p_gateway: params.gateway ?? "razorpay",
    p_idempotency_key: params.idempotencyKey ?? null,
  });
  if (error) throw error;
  return data as { id: string; total_amount: number; currency: string; status: string };
}

export async function startSupportPreview(params: {
  mode: "org_preview" | "user_preview" | "support_session";
  subjectUserId?: string | null;
  tenantId?: string | null;
  reason: string;
  ticketReference?: string | null;
}) {
  const { data, error } = await rpcClient.rpc("start_support_preview_session", {
    p_mode: params.mode,
    p_subject_user_id: params.subjectUserId ?? null,
    p_tenant_id: params.tenantId ?? null,
    p_reason: params.reason,
    p_ticket_reference: params.ticketReference ?? null,
  });
  if (error) throw error;
  return data;
}
