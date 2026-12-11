import React, { useCallback, useEffect, useMemo, useState } from "react";
import {
  Boxes,
  Calculator,
  CheckCircle2,
  Coins,
  FileText,
  Gauge,
  Lock,
  Plus,
  RefreshCw,
  ShieldCheck,
  SlidersHorizontal,
  Webhook,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { cn } from "@/lib/utils";
import { toast } from "sonner";
import {
  createPricingProduct,
  createProductVersion,
  createTenantOverride,
  decideCommercialApproval,
  fetchCommercialControlSnapshot,
  grantTenantUsageCredits,
  inspectTenantEntitlement,
  publishProductVersion,
  replacePricingTiers,
  requestCommercialApproval,
  upsertCommercialFeature,
  upsertRateCard,
  upsertUsageMeter,
  validateProductVersion,
  type CommercialControlSnapshot,
  type CommercialFeatureRow,
  type PricingProductRow,
  type TenantEntitlementResult,
  type UsageMeterRow,
} from "@/services/commercial/commercialService";
import {
  formatMinorInr,
  simulateRateCards,
  toMinorUnits,
  validatePricingTiers,
  type LimitPolicy,
  type PricingModel,
  type PricingTierInput,
  type RateCardInput,
} from "@/services/commercial/pricingCalculator";

type StudioTab =
  | "catalog"
  | "studio"
  | "features"
  | "subscriptions"
  | "entitlements"
  | "invoices";

const PRICING_MODEL_LABELS: Record<PricingModel, string> = {
  flat: "Flat Recurring",
  per_seat: "Per Seat",
  per_unit: "Per Unit / PAYG",
  tiered_graduated: "Tiered Graduated",
  tiered_volume: "Tiered Volume",
  package: "Package Bundles",
  one_time: "One-Time Fee",
  cost_plus: "Cost-Plus Dynamic",
};

const LIMIT_POLICY_LABELS: Record<LimitPolicy, string> = {
  hard_stop: "Hard Stop",
  soft_limit: "Soft Limit (Warn)",
  bill_overage: "Bill Overage",
  grace_allowance: "Grace Allowance",
  prepaid_only: "Prepaid Credits Only",
  unlimited: "Unlimited",
};

interface Props {
  initialTab?: StudioTab;
  onLogAudit?: (action: string, table: string, entityId: string, details: string) => void;
}

export const AdminCommercialControlPlane: React.FC<Props> = ({
  initialTab = "catalog",
  onLogAudit,
}) => {
  const [tab, setTab] = useState<StudioTab>(initialTab);
  const [loading, setLoading] = useState(true);
  const [data, setData] = useState<CommercialControlSnapshot | null>(null);

  // New Product form
  const [showNewProd, setShowNewProd] = useState(false);
  const [prodKey, setProdKey] = useState("");
  const [prodName, setProdName] = useState("");
  const [prodType, setProdType] = useState<PricingProductRow["product_type"]>("plan");
  const [prodAudience, setProdAudience] = useState<PricingProductRow["audience"]>("employer");

  // Pricing Studio state
  const [selectedVersionId, setSelectedVersionId] = useState<string>("");
  const [rcLineKey, setRcLineKey] = useState("base_fee");
  const [rcLabel, setRcLabel] = useState("Base Workspace Fee");
  const [rcFeatureKey, setRcFeatureKey] = useState("");
  const [rcModel, setRcModel] = useState<PricingModel>("flat");
  const [rcPriceInr, setRcPriceInr] = useState("0");
  const [rcIncluded, setRcIncluded] = useState("0");
  const [rcHardLimit, setRcHardLimit] = useState("");
  const [rcLimitPolicy, setRcLimitPolicy] = useState<LimitPolicy>("hard_stop");
  const [rcOverageInr, setRcOverageInr] = useState("");
  const [rcPackageSize, setRcPackageSize] = useState("5");
  const [rcPackagePriceInr, setRcPackagePriceInr] = useState("0");
  const [rcMarkupBps, setRcMarkupBps] = useState("2000");
  const [tierDrafts, setTierDrafts] = useState<PricingTierInput[]>([
    { tier_number: 1, unit_from: 0, unit_to: 10, unit_amount_minor: 20000, flat_amount_minor: 0 },
    { tier_number: 2, unit_from: 10, unit_to: null, unit_amount_minor: 15000, flat_amount_minor: 0 },
  ]);

  // Simulator state
  const [simSeats, setSimSeats] = useState(3);
  const [simUsageMap, setSimUsageMap] = useState<Record<string, number>>({});
  const [simCostMap, setSimCostMap] = useState<Record<string, number>>({});
  const [simBuyerState, setSimBuyerState] = useState("Karnataka");
  const [simDiscountInr, setSimDiscountInr] = useState(0);

  // Feature / Meter form
  const [newMeterKey, setNewMeterKey] = useState("");
  const [newMeterName, setNewMeterName] = useState("");
  const [newMeterEvent, setNewMeterEvent] = useState("");
  const [newMeterAgg, setNewMeterAgg] = useState<"sum" | "count" | "max" | "last" | "unique_count" | "duration">("count");
  const [newMeterUnit, setNewMeterUnit] = useState("unit");

  const [newFeatKey, setNewFeatKey] = useState("");
  const [newFeatModule, setNewFeatModule] = useState("recruitment");
  const [newFeatName, setNewFeatName] = useState("");
  const [newFeatType, setNewFeatType] = useState<"boolean" | "static" | "metered" | "quantity">("metered");
  const [newFeatMeterKey, setNewFeatMeterKey] = useState("");

  // Entitlement Inspector & Credit / Override state
  const [inspectTenantId, setInspectTenantId] = useState("");
  const [inspectFeatureKey, setInspectFeatureKey] = useState("recruitment.active_jobs");
  const [entitlementResult, setEntitlementResult] = useState<TenantEntitlementResult | null>(null);
  const [creditQty, setCreditQty] = useState("10");
  const [creditReason, setCreditReason] = useState("Onboarding credit pack grant");
  const [overrideLimit, setOverrideLimit] = useState("10");
  const [overrideReason, setOverrideReason] = useState("Temporary customer quota expansion");

  const loadSnapshot = useCallback(async () => {
    setLoading(true);
    const snap = await fetchCommercialControlSnapshot();
    setData(snap);
    if (snap && snap.versions.length > 0 && !selectedVersionId) {
      setSelectedVersionId(snap.versions[0].id);
    }
    if (snap && snap.tenants.length > 0 && !inspectTenantId) {
      setInspectTenantId(snap.tenants[0].id);
    }
    setLoading(false);
  }, [selectedVersionId, inspectTenantId]);

  useEffect(() => {
    void loadSnapshot();
  }, [loadSnapshot]);

  const selectedVersion = useMemo(
    () => data?.versions.find((v) => v.id === selectedVersionId) ?? null,
    [data, selectedVersionId]
  );

  const selectedProduct = useMemo(
    () => (selectedVersion ? data?.products.find((p) => p.id === selectedVersion.product_id) ?? null : null),
    [data, selectedVersion]
  );

  const versionRateCards = useMemo<RateCardInput[]>(() => {
    if (!data || !selectedVersionId) return [];
    const featById = new Map(data.features.map((f) => [f.id, f.feature_key]));
    return data.rate_cards
      .filter((rc) => rc.product_version_id === selectedVersionId)
      .map((rc) => ({
        id: rc.id,
        line_item_key: rc.line_item_key,
        feature_key: rc.feature_id ? featById.get(rc.feature_id) ?? null : null,
        invoice_label: rc.invoice_label,
        pricing_model: rc.pricing_model,
        price_amount_minor: Number(rc.price_amount_minor),
        setup_fee_minor: Number(rc.setup_fee_minor ?? 0),
        unit_key: rc.unit_key,
        included_quantity: Number(rc.included_quantity),
        hard_limit_quantity: rc.hard_limit_quantity !== null ? Number(rc.hard_limit_quantity) : null,
        limit_policy: rc.limit_policy,
        grace_quantity: Number(rc.grace_quantity ?? 0),
        overage_enabled: rc.overage_enabled,
        overage_unit_amount_minor: rc.overage_unit_amount_minor !== null ? Number(rc.overage_unit_amount_minor) : null,
        package_size: rc.package_size !== null ? Number(rc.package_size) : null,
        package_price_minor: rc.package_price_minor !== null ? Number(rc.package_price_minor) : null,
        markup_basis_points: rc.markup_basis_points !== null ? Number(rc.markup_basis_points) : null,
        tiers: data.tiers
          .filter((t) => t.rate_card_id === rc.id)
          .map((t) => ({
            tier_number: Number(t.tier_number),
            unit_from: Number(t.unit_from),
            unit_to: t.unit_to !== null ? Number(t.unit_to) : null,
            unit_amount_minor: Number(t.unit_amount_minor),
            flat_amount_minor: Number(t.flat_amount_minor),
          })),
      }));
  }, [data, selectedVersionId]);

  const simulation = useMemo(
    () =>
      simulateRateCards({
        rateCards: versionRateCards,
        usageByKey: simUsageMap,
        costsByKey: Object.fromEntries(
          Object.entries(simCostMap).map(([k, inr]) => [k, toMinorUnits(inr)])
        ),
        seats: simSeats,
        currency: selectedVersion?.currency?.trim() || "INR",
        discountMinor: toMinorUnits(simDiscountInr),
        buyerState: simBuyerState,
      }),
    [versionRateCards, simUsageMap, simCostMap, simSeats, selectedVersion, simDiscountInr, simBuyerState]
  );

  const tierValidation = useMemo(() => validatePricingTiers(tierDrafts), [tierDrafts]);

  const applyBoundaryPreset = (mode: "zero" | "exact" | "plus_one" | "tier_edge" | "high") => {
    const next: Record<string, number> = {};
    for (const rc of versionRateCards) {
      const k = rc.feature_key || rc.line_item_key;
      const inc = rc.included_quantity || 0;
      if (mode === "zero") next[k] = 0;
      else if (mode === "exact") next[k] = inc;
      else if (mode === "plus_one") next[k] = inc + 1;
      else if (mode === "tier_edge") next[k] = inc + (rc.tiers?.[0]?.unit_to ?? 10);
      else next[k] = Math.max(inc * 4, 100);
    }
    setSimUsageMap(next);
    if (mode === "zero") setSimSeats(1);
    else if (mode === "high") setSimSeats(15);
  };

  const handleCreateProduct = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!prodKey.trim() || !prodName.trim()) return;
    try {
      const p = await createPricingProduct({
        product_key: prodKey.trim().toLowerCase().replace(/[^a-z0-9_]+/g, "_"),
        product_type: prodType,
        display_name: prodName.trim(),
        audience: prodAudience,
      });
      const v = await createProductVersion({
        product_id: p.id,
        currency: "INR",
        billing_interval: prodType === "one_time" || prodType === "credit_pack" ? "one_time" : "month",
        change_summary: "Initial draft v1 created in Pricing Studio",
      });
      setSelectedVersionId(v.id);
      setProdKey("");
      setProdName("");
      setShowNewProd(false);
      onLogAudit?.("catalog.product_created", "pricing_products", p.product_key, `Created ${p.display_name} (v1 draft)`);
      toast.success(`Created draft product "${p.display_name}" (v1)`);
      await loadSnapshot();
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Failed to create product");
    }
  };

  const handleSaveRateCard = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedVersionId || !rcLineKey.trim()) return;
    if ((rcModel === "tiered_graduated" || rcModel === "tiered_volume") && !tierValidation.valid) {
      toast.error(tierValidation.errors[0]);
      return;
    }
    try {
      const saved = await upsertRateCard({
        product_version_id: selectedVersionId,
        feature_key: rcFeatureKey || undefined,
        line_item_key: rcLineKey.trim(),
        invoice_label: rcLabel.trim() || rcLineKey.trim(),
        pricing_model: rcModel,
        price_amount_minor: toMinorUnits(Number(rcPriceInr) || 0),
        included_quantity: Number(rcIncluded) || 0,
        hard_limit_quantity: rcHardLimit.trim() ? Number(rcHardLimit) : null,
        limit_policy: rcLimitPolicy,
        overage_enabled: rcLimitPolicy === "bill_overage",
        overage_unit_amount_minor: rcOverageInr.trim() ? toMinorUnits(Number(rcOverageInr)) : null,
        package_size: rcModel === "package" ? Number(rcPackageSize) || 5 : null,
        package_price_minor: rcModel === "package" ? toMinorUnits(Number(rcPackagePriceInr) || 0) : null,
        markup_basis_points: rcModel === "cost_plus" ? Number(rcMarkupBps) || 2000 : null,
      });
      if (rcModel === "tiered_graduated" || rcModel === "tiered_volume") {
        await replacePricingTiers(saved.id, tierDrafts);
      }
      toast.success(`Rate card "${saved.invoice_label}" saved to draft version`);
      await loadSnapshot();
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Failed to save rate card");
    }
  };

  const handleValidateAndPublish = async (withApprovalRequest: boolean) => {
    if (!selectedVersionId) return;
    try {
      const val = await validateProductVersion(selectedVersionId);
      if (!val.valid) {
        toast.error(`Validation failed: ${val.errors.join(" · ")}`);
        return;
      }
      if (withApprovalRequest) {
        await requestCommercialApproval({
          approvalType: "price_publish",
          targetType: "pricing_product_versions",
          targetId: selectedVersionId,
          reason: `Publish ${selectedProduct?.display_name ?? "product"} v${selectedVersion?.version_number}`,
          snapshot: { rate_cards: versionRateCards },
        });
        toast.success("Dual-control approval request submitted to Finance / Pricing Approver");
      } else {
        await publishProductVersion(selectedVersionId);
        onLogAudit?.("pricing.version_published", "pricing_product_versions", selectedVersionId, "Published immutable product version");
        toast.success("Published! Version is now immutable and active in catalog.");
      }
      await loadSnapshot();
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Action failed");
    }
  };

  const handleInspectEntitlement = async () => {
    if (!inspectTenantId || !inspectFeatureKey) return;
    try {
      const res = await inspectTenantEntitlement(inspectTenantId, inspectFeatureKey);
      setEntitlementResult(res);
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Could not resolve entitlement");
    }
  };

  const handleGrantCredits = async () => {
    if (!inspectTenantId || !inspectFeatureKey) return;
    try {
      await grantTenantUsageCredits({
        tenantId: inspectTenantId,
        featureKey: inspectFeatureKey,
        quantity: Number(creditQty) || 1,
        reason: creditReason.trim() || "Admin credit grant",
      });
      toast.success(`Granted ${creditQty} credits for ${inspectFeatureKey}`);
      await handleInspectEntitlement();
      await loadSnapshot();
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Failed to grant credits");
    }
  };

  const handleCreateOverride = async () => {
    if (!inspectTenantId || !inspectFeatureKey) return;
    try {
      await createTenantOverride({
        tenantId: inspectTenantId,
        featureKey: inspectFeatureKey,
        enabled: true,
        limitQuantity: Number(overrideLimit) || 5,
        limitPolicy: "hard_stop",
        reason: overrideReason.trim() || "Admin override",
        expiresAt: new Date(Date.now() + 86400000 * 30).toISOString(),
      });
      toast.success(`Created 30-day override for ${inspectFeatureKey}`);
      await handleInspectEntitlement();
      await loadSnapshot();
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Failed to create override");
    }
  };

  if (loading && !data) {
    return (
      <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-8 text-center text-sm text-[#6b7487]">
        Loading B2B Commercial Control Plane...
      </div>
    );
  }

  if (!data) {
    return (
      <div className="rounded-xl border border-[#f97316]/30 bg-[#fff7ed] p-5 text-sm text-[#9a3412]">
        <p className="font-semibold text-[#002C66]">Commercial Engine Schema Pending Migration</p>
        <p className="mt-1 text-xs leading-relaxed">
          Apply the additive Phase 0–4 migrations (`20261208100000`–`20261208100400`) to enable the live Product Catalog, Pricing Studio, Usage Metering, and GST Invoicing Control Plane.
        </p>
      </div>
    );
  }

  const tabs: Array<{ id: StudioTab; label: string; icon: React.ComponentType<{ className?: string }> }> = [
    { id: "catalog", label: `Product Catalog (${data.products.length})`, icon: Boxes },
    { id: "studio", label: "Pricing Studio & Simulator", icon: Calculator },
    { id: "features", label: `Features (${data.features.length}) & Meters (${data.meters.length})`, icon: SlidersHorizontal },
    { id: "subscriptions", label: `Subscriptions (${data.subscriptions.length}) & Approvals (${data.approvals.filter((a) => a.status === "pending").length})`, icon: ShieldCheck },
    { id: "entitlements", label: "Usage & Entitlement Inspector", icon: Gauge },
    { id: "invoices", label: `GST Invoices (${data.invoices.length}) & Webhooks`, icon: FileText },
  ];

  return (
    <div className="space-y-5">
      {/* KPI Header Strip */}
      <div className="grid grid-cols-2 lg:grid-cols-5 gap-3">
        {[
          { label: "Catalog Products", value: String(data.products.length), meta: `${data.versions.filter((v) => v.status === "published").length} published versions` },
          { label: "Billable Features", value: String(data.features.length), meta: `${data.meters.length} registered meters` },
          { label: "Active Subscriptions", value: String(data.subscriptions.filter((s) => s.status === "active" || s.status === "trialing").length), meta: `${data.contracts.length} custom contracts` },
          { label: "Pending Approvals", value: String(data.approvals.filter((a) => a.status === "pending").length), meta: "Dual-control governance" },
          { label: "GST Invoices", value: String(data.invoices.length), meta: `${data.webhooks.length} provider webhooks logged` },
        ].map((kpi) => (
          <div key={kpi.label} className="rounded-xl border border-[#111827]/[0.08] bg-[#f5f7fa] p-4">
            <p className="text-[11px] font-medium text-[#6b7487]">{kpi.label}</p>
            <p className="mt-1.5 text-2xl font-semibold text-[#002C66] tabular-nums">{kpi.value}</p>
            <p className="mt-1 text-[11px] text-[#6b7487]">{kpi.meta}</p>
          </div>
        ))}
      </div>

      {/* Sub-Navigation + Refresh */}
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap gap-1 rounded-lg border border-[#111827]/[0.08] bg-[#f5f7fa] p-1">
          {tabs.map((t) => {
            const Icon = t.icon;
            return (
              <button
                key={t.id}
                type="button"
                onClick={() => setTab(t.id)}
                className={cn(
                  "inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs font-medium transition-colors cursor-pointer",
                  tab === t.id
                    ? "bg-[#002C66] text-white"
                    : "text-[#475569] hover:text-[#002C66]"
                )}
              >
                <Icon className="h-3.5 w-3.5" />
                {t.label}
              </button>
            );
          })}
        </div>
        <Button size="sm" variant="outline" onClick={() => void loadSnapshot()} className="gap-1.5 text-xs">
          <RefreshCw className="h-3.5 w-3.5" /> Refresh Live State
        </Button>
      </div>

      {/* TAB 1: PRODUCT CATALOG */}
      {tab === "catalog" && (
        <div className="space-y-4">
          <div className="flex items-center justify-between">
            <div>
              <h3 className="text-sm font-semibold text-[#002C66]">Versioned Product Catalog</h3>
              <p className="text-xs text-[#6b7487]">
                Published versions are immutable. Editing prices mints a new draft version while grandfathering active subscriptions.
              </p>
            </div>
            <Button
              size="sm"
              className="bg-[#002C66] hover:bg-[#002250] text-white gap-1.5 text-xs"
              onClick={() => setShowNewProd((v) => !v)}
            >
              <Plus className="h-3.5 w-3.5" /> New Product
            </Button>
          </div>

          {showNewProd && (
            <form onSubmit={handleCreateProduct} className="grid sm:grid-cols-5 gap-3 rounded-xl border border-[#111827]/10 bg-[#f5f7fa] p-4">
              <Input placeholder="product_key (e.g. employer_scale)" value={prodKey} onChange={(e) => setProdKey(e.target.value)} required />
              <Input placeholder="Display Name" value={prodName} onChange={(e) => setProdName(e.target.value)} required />
              <select
                value={prodType}
                onChange={(e) => setProdType(e.target.value as PricingProductRow["product_type"])}
                className="h-10 rounded-md border border-input bg-white px-3 text-xs"
              >
                <option value="plan">Plan</option>
                <option value="addon">Add-on</option>
                <option value="credit_pack">Credit Pack</option>
                <option value="one_time">One-Time SKU</option>
                <option value="service">Service</option>
              </select>
              <select
                value={prodAudience}
                onChange={(e) => setProdAudience(e.target.value as PricingProductRow["audience"])}
                className="h-10 rounded-md border border-input bg-white px-3 text-xs"
              >
                <option value="employer">Employer</option>
                <option value="candidate">Candidate</option>
                <option value="all">All</option>
              </select>
              <Button type="submit" className="bg-[#f97316] hover:bg-[#ea580c] text-white text-xs">
                Create Draft v1
              </Button>
            </form>
          )}

          <div className="overflow-x-auto rounded-xl border border-[#111827]/[0.08] bg-white">
            <table className="w-full text-left text-xs">
              <thead className="border-b border-[#111827]/[0.08] bg-[#f5f7fa] text-[#475569]">
                <tr>
                  <th className="px-4 py-3 font-semibold">Product & Key</th>
                  <th className="px-3 py-3 font-semibold">Type</th>
                  <th className="px-3 py-3 font-semibold">Audience</th>
                  <th className="px-3 py-3 font-semibold">Versions</th>
                  <th className="px-3 py-3 font-semibold">Status</th>
                  <th className="px-4 py-3 text-right font-semibold">Actions</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[#111827]/[0.06]">
                {data.products.map((p) => {
                  const pVersions = data.versions.filter((v) => v.product_id === p.id);
                  const latest = pVersions[0];
                  return (
                    <tr key={p.id} className="hover:bg-[#f8fafc]">
                      <td className="px-4 py-3">
                        <div className="font-semibold text-[#111827]">{p.display_name}</div>
                        <div className="font-mono text-[11px] text-[#6b7487]">{p.product_key}</div>
                      </td>
                      <td className="px-3 py-3 capitalize">{p.product_type.replace("_", " ")}</td>
                      <td className="px-3 py-3 capitalize">{p.audience}</td>
                      <td className="px-3 py-3">
                        <div className="flex flex-wrap gap-1">
                          {pVersions.map((v) => (
                            <span
                              key={v.id}
                              className={cn(
                                "inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-semibold",
                                v.status === "published"
                                  ? "bg-emerald-50 text-emerald-700 border border-emerald-200"
                                  : "bg-amber-50 text-amber-700 border border-amber-200"
                              )}
                            >
                              {v.status === "published" && <Lock className="h-2.5 w-2.5" />}
                              v{v.version_number} ({v.status})
                            </span>
                          ))}
                        </div>
                      </td>
                      <td className="px-3 py-3">
                        <span className="rounded-full bg-[#f5f7fa] px-2 py-0.5 text-[11px] font-medium capitalize text-[#002C66]">
                          {p.status}
                        </span>
                      </td>
                      <td className="px-4 py-3 text-right space-x-1.5">
                        {latest && (
                          <Button
                            size="sm"
                            variant="outline"
                            className="h-7 text-[11px]"
                            onClick={() => {
                              setSelectedVersionId(latest.id);
                              setTab("studio");
                            }}
                          >
                            Open Studio
                          </Button>
                        )}
                        <Button
                          size="sm"
                          variant="outline"
                          className="h-7 text-[11px]"
                          onClick={async () => {
                            try {
                              const nv = await createProductVersion({
                                product_id: p.id,
                                currency: "INR",
                                billing_interval: p.product_type === "one_time" || p.product_type === "credit_pack" ? "one_time" : "month",
                                change_summary: "New draft version",
                              });
                              setSelectedVersionId(nv.id);
                              setTab("studio");
                              toast.success(`Drafted v${nv.version_number} for ${p.display_name}`);
                              await loadSnapshot();
                            } catch (err) {
                              toast.error(err instanceof Error ? err.message : "Failed to create draft version");
                            }
                          }}
                        >
                          + New Version
                        </Button>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* TAB 2: PRICING STUDIO & DETERMINISTIC SIMULATOR */}
      {tab === "studio" && (
        <div className="grid lg:grid-cols-12 gap-5">
          {/* Left: Version & Rate Card Builder */}
          <div className="lg:col-span-7 space-y-4">
            <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <label className="text-xs font-semibold text-[#002C66]">
                  Selected Product Version
                  <select
                    value={selectedVersionId}
                    onChange={(e) => setSelectedVersionId(e.target.value)}
                    className="mt-1 block w-full min-w-[260px] rounded-md border border-input bg-[#f5f7fa] px-3 py-2 text-xs font-medium"
                  >
                    {data.versions.map((v) => {
                      const prod = data.products.find((p) => p.id === v.product_id);
                      return (
                        <option key={v.id} value={v.id}>
                          {prod?.display_name ?? v.product_id} — v{v.version_number} [{v.status.toUpperCase()}] ({v.currency.trim()}/{v.billing_interval})
                        </option>
                      );
                    })}
                  </select>
                </label>

                {selectedVersion && selectedVersion.status === "draft" && (
                  <div className="flex flex-wrap gap-2">
                    <Button size="sm" variant="outline" className="text-xs" onClick={() => void handleValidateAndPublish(true)}>
                      Request Approval
                    </Button>
                    <Button
                      size="sm"
                      className="bg-[#002C66] hover:bg-[#002250] text-white text-xs gap-1"
                      onClick={() => void handleValidateAndPublish(false)}
                    >
                      <CheckCircle2 className="h-3.5 w-3.5" /> Validate & Publish
                    </Button>
                  </div>
                )}
                {selectedVersion?.status === "published" && (
                  <span className="inline-flex items-center gap-1 rounded-full bg-emerald-50 px-3 py-1 text-xs font-semibold text-emerald-700 border border-emerald-200">
                    <Lock className="h-3 w-3" /> Immutable Published Version
                  </span>
                )}
              </div>

              {/* Existing Rate Cards Table */}
              <div className="rounded-lg border border-[#111827]/[0.08] overflow-hidden">
                <table className="w-full text-left text-xs">
                  <thead className="bg-[#f5f7fa] text-[#475569]">
                    <tr>
                      <th className="px-3 py-2">Rate Card</th>
                      <th className="px-2 py-2">Model</th>
                      <th className="px-2 py-2">Price / Included</th>
                      <th className="px-2 py-2">Policy</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-[#111827]/[0.06]">
                    {versionRateCards.length === 0 ? (
                      <tr>
                        <td colSpan={4} className="px-3 py-4 text-center text-[#6b7487]">
                          No rate cards yet. Add your first rate card below.
                        </td>
                      </tr>
                    ) : (
                      versionRateCards.map((rc) => (
                        <tr key={rc.line_item_key}>
                          <td className="px-3 py-2">
                            <div className="font-medium text-[#111827]">{rc.invoice_label}</div>
                            <div className="font-mono text-[10px] text-[#6b7487]">{rc.feature_key || rc.line_item_key}</div>
                          </td>
                          <td className="px-2 py-2">{PRICING_MODEL_LABELS[rc.pricing_model]}</td>
                          <td className="px-2 py-2 tabular-nums">
                            {rc.pricing_model === "package"
                              ? `${formatMinorInr(rc.package_price_minor ?? 0, selectedVersion?.currency?.trim() || "INR")} / ${rc.package_size ?? 1}`
                              : rc.pricing_model === "cost_plus"
                                ? `Cost + ${((rc.markup_basis_points ?? 0) / 100).toFixed(2)}%`
                                : rc.pricing_model === "tiered_graduated" || rc.pricing_model === "tiered_volume"
                                  ? `${rc.tiers?.length ?? 0} tiers`
                                  : formatMinorInr(rc.price_amount_minor, selectedVersion?.currency?.trim() || "INR")}{" "}
                            · incl. {rc.included_quantity}
                          </td>
                          <td className="px-2 py-2">{LIMIT_POLICY_LABELS[rc.limit_policy]}</td>
                        </tr>
                      ))
                    )}
                  </tbody>
                </table>
              </div>
            </div>

            {/* Typed Rate Card Authoring Form (Draft only) */}
            {selectedVersion?.status === "draft" && (
              <form onSubmit={handleSaveRateCard} className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
                <h4 className="text-xs font-semibold uppercase tracking-wider text-[#002C66]">
                  Add / Update Typed Rate Card (Zero Arbitrary Formulas)
                </h4>
                <div className="grid sm:grid-cols-2 gap-3">
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Line Item Key</label>
                    <Input value={rcLineKey} onChange={(e) => setRcLineKey(e.target.value)} required />
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Customer Invoice Label</label>
                    <Input value={rcLabel} onChange={(e) => setRcLabel(e.target.value)} required />
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Commercial Feature (Optional for Base Fee)</label>
                    <select
                      value={rcFeatureKey}
                      onChange={(e) => setRcFeatureKey(e.target.value)}
                      className="h-10 w-full rounded-md border border-input bg-white px-3 text-xs"
                    >
                      <option value="">None (Flat Workspace Fee)</option>
                      {data.features.map((f) => (
                        <option key={f.id} value={f.feature_key}>
                          {f.display_name} ({f.feature_key})
                        </option>
                      ))}
                    </select>
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Pricing Model</label>
                    <select
                      value={rcModel}
                      onChange={(e) => setRcModel(e.target.value as PricingModel)}
                      className="h-10 w-full rounded-md border border-input bg-white px-3 text-xs"
                    >
                      {Object.entries(PRICING_MODEL_LABELS).map(([k, lbl]) => (
                        <option key={k} value={k}>{lbl}</option>
                      ))}
                    </select>
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Unit / Base Price (INR)</label>
                    <Input type="number" min="0" step="0.01" value={rcPriceInr} onChange={(e) => setRcPriceInr(e.target.value)} />
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Limit Policy</label>
                    <select
                      value={rcLimitPolicy}
                      onChange={(e) => setRcLimitPolicy(e.target.value as LimitPolicy)}
                      className="h-10 w-full rounded-md border border-input bg-white px-3 text-xs"
                    >
                      {Object.entries(LIMIT_POLICY_LABELS).map(([k, lbl]) => (
                        <option key={k} value={k}>{lbl}</option>
                      ))}
                    </select>
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Included Allowance Qty</label>
                    <Input type="number" min="0" value={rcIncluded} onChange={(e) => setRcIncluded(e.target.value)} />
                  </div>
                  <div>
                    <label className="text-[11px] font-medium text-[#475569]">Hard Cap (Blank = Unlimited)</label>
                    <Input type="number" min="0" placeholder="Optional" value={rcHardLimit} onChange={(e) => setRcHardLimit(e.target.value)} />
                  </div>
                  {rcLimitPolicy === "bill_overage" && (
                    <div>
                      <label className="text-[11px] font-medium text-[#475569]">Overage Unit Price (INR)</label>
                      <Input type="number" min="0" step="0.01" value={rcOverageInr} onChange={(e) => setRcOverageInr(e.target.value)} />
                    </div>
                  )}
                  {rcModel === "package" && (
                    <>
                      <div>
                        <label className="text-[11px] font-medium text-[#475569]">Package Size (Units)</label>
                        <Input type="number" min="1" value={rcPackageSize} onChange={(e) => setRcPackageSize(e.target.value)} />
                      </div>
                      <div>
                        <label className="text-[11px] font-medium text-[#475569]">Package Price (INR)</label>
                        <Input type="number" min="0" step="0.01" value={rcPackagePriceInr} onChange={(e) => setRcPackagePriceInr(e.target.value)} />
                      </div>
                    </>
                  )}
                  {rcModel === "cost_plus" && (
                    <div>
                      <label className="text-[11px] font-medium text-[#475569]">Approved Markup (Basis Points, 2000 = 20%)</label>
                      <Input type="number" min="0" value={rcMarkupBps} onChange={(e) => setRcMarkupBps(e.target.value)} />
                    </div>
                  )}
                </div>

                {(rcModel === "tiered_graduated" || rcModel === "tiered_volume") && (
                  <div className="rounded-lg border border-[#111827]/10 bg-[#f5f7fa] p-3 space-y-2">
                    <div className="flex items-center justify-between">
                      <span className="text-xs font-semibold text-[#002C66]">Tier Schedule (Contiguous Validation)</span>
                      <Button
                        type="button"
                        size="sm"
                        variant="outline"
                        className="h-6 text-[11px]"
                        onClick={() => {
                          const last = tierDrafts[tierDrafts.length - 1];
                          const nextFrom = last?.unit_to ?? (last ? last.unit_from + 10 : 0);
                          setTierDrafts([
                            ...tierDrafts.slice(0, -1),
                            ...(last ? [{ ...last, unit_to: nextFrom }] : []),
                            { tier_number: tierDrafts.length + 1, unit_from: nextFrom, unit_to: null, unit_amount_minor: 10000, flat_amount_minor: 0 },
                          ]);
                        }}
                      >
                        + Add Tier
                      </Button>
                    </div>
                    {tierDrafts.map((t, idx) => (
                      <div key={t.tier_number} className="grid grid-cols-4 gap-2 text-xs">
                        <Input
                          type="number"
                          value={t.unit_from}
                          onChange={(e) => {
                            const next = [...tierDrafts];
                            next[idx] = { ...t, unit_from: Number(e.target.value) };
                            setTierDrafts(next);
                          }}
                          placeholder="From"
                        />
                        <Input
                          type="number"
                          value={t.unit_to ?? ""}
                          onChange={(e) => {
                            const next = [...tierDrafts];
                            next[idx] = { ...t, unit_to: e.target.value === "" ? null : Number(e.target.value) };
                            setTierDrafts(next);
                          }}
                          placeholder="∞ (Open)"
                        />
                        <Input
                          type="number"
                          value={t.unit_amount_minor / 100}
                          onChange={(e) => {
                            const next = [...tierDrafts];
                            next[idx] = { ...t, unit_amount_minor: toMinorUnits(Number(e.target.value)) };
                            setTierDrafts(next);
                          }}
                          placeholder="₹ / Unit"
                        />
                        <Input
                          type="number"
                          value={t.flat_amount_minor / 100}
                          onChange={(e) => {
                            const next = [...tierDrafts];
                            next[idx] = { ...t, flat_amount_minor: toMinorUnits(Number(e.target.value)) };
                            setTierDrafts(next);
                          }}
                          placeholder="₹ Flat"
                        />
                      </div>
                    ))}
                    {!tierValidation.valid && (
                      <p className="text-[11px] font-medium text-red-600">{tierValidation.errors.join(" ")}</p>
                    )}
                  </div>
                )}

                <Button type="submit" className="bg-[#f97316] hover:bg-[#ea580c] text-white text-xs">
                  Save Rate Card to Draft
                </Button>
              </form>
            )}
          </div>

          {/* Right: Live Deterministic Pricing Simulator */}
          <div className="lg:col-span-5 space-y-4">
            <div className="rounded-xl border border-[#002C66]/20 bg-[#002C66] p-4 text-white space-y-3">
              <div className="flex items-center justify-between">
                <h4 className="text-sm font-semibold">Deterministic Pricing Simulator</h4>
                <span className="rounded-full bg-[#f97316] px-2.5 py-0.5 text-[10px] font-bold uppercase">
                  Estimate Only
                </span>
              </div>
              <div className="flex flex-wrap gap-1.5">
                {(
                  [
                    ["zero", "0 Usage"],
                    ["exact", "Exact Quota"],
                    ["plus_one", "Quota + 1"],
                    ["tier_edge", "Tier Edge"],
                    ["high", "High Volume"],
                  ] as const
                ).map(([k, lbl]) => (
                  <button
                    key={k}
                    type="button"
                    onClick={() => applyBoundaryPreset(k)}
                    className="rounded-md bg-white/10 hover:bg-white/20 px-2.5 py-1 text-[11px] font-medium cursor-pointer"
                  >
                    {lbl}
                  </button>
                ))}
              </div>

              <div className="grid grid-cols-2 gap-2 pt-1">
                <label className="text-[11px] text-white/80">
                  Seats
                  <Input
                    type="number"
                    min="1"
                    value={simSeats}
                    onChange={(e) => setSimSeats(Math.max(1, Number(e.target.value)))}
                    className="mt-1 h-8 bg-white text-[#111827] text-xs"
                  />
                </label>
                <label className="text-[11px] text-white/80">
                  Buyer State (GST Split)
                  <select
                    value={simBuyerState}
                    onChange={(e) => setSimBuyerState(e.target.value)}
                    className="mt-1 h-8 w-full rounded-md bg-white px-2 text-[#111827] text-xs"
                  >
                    <option value="Karnataka">Karnataka (CGST 9% + SGST 9%)</option>
                    <option value="Maharashtra">Maharashtra (IGST 18%)</option>
                    <option value="Delhi">Delhi (IGST 18%)</option>
                    <option value="Tamil Nadu">Tamil Nadu (IGST 18%)</option>
                  </select>
                </label>
                <label className="text-[11px] text-white/80 col-span-2">
                  Contract Discount (INR)
                  <Input
                    type="number"
                    min="0"
                    value={simDiscountInr}
                    onChange={(e) => setSimDiscountInr(Math.max(0, Number(e.target.value)))}
                    className="mt-1 h-8 bg-white text-[#111827] text-xs"
                  />
                </label>
              </div>

              {versionRateCards
                .filter(
                  (rc) =>
                    (rc.pricing_model !== "flat" && rc.pricing_model !== "one_time" && rc.pricing_model !== "per_seat" && rc.pricing_model !== "cost_plus") ||
                    (rc.pricing_model === "flat" && rc.overage_enabled)
                )
                .map((rc) => {
                  const key = rc.feature_key || rc.line_item_key;
                  return (
                    <label key={key} className="block text-[11px] text-white/80">
                      Sample Usage · {rc.invoice_label} (incl. {rc.included_quantity})
                      <Input
                        type="number"
                        min="0"
                        value={simUsageMap[key] ?? 0}
                        onChange={(e) =>
                          setSimUsageMap((prev) => ({ ...prev, [key]: Math.max(0, Number(e.target.value)) }))
                        }
                        className="mt-1 h-8 bg-white text-[#111827] text-xs"
                      />
                    </label>
                  );
                })}

              {versionRateCards
                .filter((rc) => rc.pricing_model === "cost_plus")
                .map((rc) => {
                  const key = rc.feature_key || rc.line_item_key;
                  return (
                    <label key={`cost-${key}`} className="block text-[11px] text-white/80">
                      Underlying Cost ({simulation.currency}) · {rc.invoice_label} (+{((rc.markup_basis_points ?? 0) / 100).toFixed(1)}%)
                      <Input
                        type="number"
                        min="0"
                        step="0.01"
                        value={simCostMap[key] ?? 0}
                        onChange={(e) =>
                          setSimCostMap((prev) => ({ ...prev, [key]: Math.max(0, Number(e.target.value)) }))
                        }
                        className="mt-1 h-8 bg-white text-[#111827] text-xs"
                      />
                    </label>
                  );
                })}
            </div>

            {/* Line-by-line Arithmetic Output */}
            <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3 text-xs">
              <h5 className="font-semibold text-[#002C66]">Line-Item Rating Breakdown</h5>
              <div className="space-y-2">
                {simulation.lines.map((l) => (
                  <div key={l.line_item_key} className="flex items-start justify-between gap-2 border-b border-[#111827]/[0.06] pb-2">
                    <div>
                      <p className="font-medium text-[#111827]">{l.invoice_label}</p>
                      <p className="text-[11px] text-[#6b7487]">{l.breakdown}</p>
                    </div>
                    <span className="font-semibold tabular-nums text-[#002C66]">
                      {formatMinorInr(l.amount_minor, simulation.currency)}
                    </span>
                  </div>
                ))}
              </div>
              <div className="space-y-1 pt-1 text-xs">
                <div className="flex justify-between text-[#475569]">
                  <span>Subtotal</span>
                  <span className="tabular-nums">{formatMinorInr(simulation.subtotal_minor, simulation.currency)}</span>
                </div>
                {simulation.discount_minor > 0 && (
                  <div className="flex justify-between text-emerald-700">
                    <span>Discount</span>
                    <span className="tabular-nums">-{formatMinorInr(simulation.discount_minor, simulation.currency)}</span>
                  </div>
                )}
                {simulation.cgst_minor > 0 && (
                  <>
                    <div className="flex justify-between text-[#475569]">
                      <span>CGST ({simulation.gst_rate / 2}%)</span>
                      <span className="tabular-nums">{formatMinorInr(simulation.cgst_minor, simulation.currency)}</span>
                    </div>
                    <div className="flex justify-between text-[#475569]">
                      <span>SGST ({simulation.gst_rate / 2}%)</span>
                      <span className="tabular-nums">{formatMinorInr(simulation.sgst_minor, simulation.currency)}</span>
                    </div>
                  </>
                )}
                {simulation.igst_minor > 0 && (
                  <div className="flex justify-between text-[#475569]">
                    <span>IGST ({simulation.gst_rate}%)</span>
                    <span className="tabular-nums">{formatMinorInr(simulation.igst_minor, simulation.currency)}</span>
                  </div>
                )}
                <div className="flex justify-between border-t border-[#002C66]/20 pt-2 text-sm font-bold text-[#002C66]">
                  <span>Estimated Total</span>
                  <span className="tabular-nums">{formatMinorInr(simulation.total_minor, simulation.currency)}</span>
                </div>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* TAB 3: FEATURE & METER CATALOG */}
      {tab === "features" && (
        <div className="grid lg:grid-cols-2 gap-5">
          <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
            <h4 className="text-sm font-semibold text-[#002C66]">Commercial Features ({data.features.length})</h4>
            <form
              className="grid sm:grid-cols-2 gap-2 rounded-lg bg-[#f5f7fa] p-3"
              onSubmit={async (e) => {
                e.preventDefault();
                if (!newFeatKey.trim() || !newFeatName.trim()) return;
                try {
                  await upsertCommercialFeature({
                    feature_key: newFeatKey.trim(),
                    module_key: newFeatModule.trim(),
                    display_name: newFeatName.trim(),
                    entitlement_type: newFeatType,
                    meter_key: newFeatType === "metered" ? newFeatMeterKey : undefined,
                  });
                  setNewFeatKey("");
                  setNewFeatName("");
                  toast.success("Commercial feature registered");
                  await loadSnapshot();
                } catch (err) {
                  toast.error(err instanceof Error ? err.message : "Failed to save feature");
                }
              }}
            >
              <Input placeholder="feature_key (e.g. api.request_count)" value={newFeatKey} onChange={(e) => setNewFeatKey(e.target.value)} required />
              <Input placeholder="Display Name" value={newFeatName} onChange={(e) => setNewFeatName(e.target.value)} required />
              <Input placeholder="Module (recruitment / ai_hub)" value={newFeatModule} onChange={(e) => setNewFeatModule(e.target.value)} />
              <select value={newFeatType} onChange={(e) => setNewFeatType(e.target.value as CommercialFeatureRow["entitlement_type"])} className="h-10 rounded-md border bg-white px-2 text-xs">
                <option value="metered">Metered</option>
                <option value="quantity">Quantity</option>
                <option value="boolean">Boolean</option>
                <option value="static">Static Config</option>
              </select>
              {newFeatType === "metered" && (
                <select value={newFeatMeterKey} onChange={(e) => setNewFeatMeterKey(e.target.value)} className="h-10 rounded-md border bg-white px-2 text-xs sm:col-span-2" required>
                  <option value="">Select Usage Meter...</option>
                  {data.meters.map((m) => (
                    <option key={m.id} value={m.meter_key}>{m.display_name} ({m.meter_key})</option>
                  ))}
                </select>
              )}
              <Button type="submit" size="sm" className="bg-[#002C66] text-white sm:col-span-2 text-xs">
                Register Feature
              </Button>
            </form>
            <div className="divide-y divide-[#111827]/[0.06] text-xs max-h-[380px] overflow-y-auto">
              {data.features.map((f) => (
                <div key={f.id} className="py-2.5 flex items-center justify-between gap-2">
                  <div>
                    <p className="font-medium text-[#111827]">{f.display_name}</p>
                    <p className="font-mono text-[10px] text-[#6b7487]">
                      {f.feature_key} · {f.entitlement_type}{f.meter_key ? ` · meter: ${f.meter_key}` : ""}
                    </p>
                  </div>
                  <span className="rounded-full bg-[#f5f7fa] px-2 py-0.5 text-[10px] font-medium text-[#002C66]">
                    {f.backend_enforcement_ref || "catalog-only"}
                  </span>
                </div>
              ))}
            </div>
          </div>

          <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
            <h4 className="text-sm font-semibold text-[#002C66]">Usage Meters ({data.meters.length})</h4>
            <form
              className="grid sm:grid-cols-2 gap-2 rounded-lg bg-[#f5f7fa] p-3"
              onSubmit={async (e) => {
                e.preventDefault();
                if (!newMeterKey.trim() || !newMeterName.trim() || !newMeterEvent.trim()) return;
                try {
                  await upsertUsageMeter({
                    meter_key: newMeterKey.trim(),
                    display_name: newMeterName.trim(),
                    event_name: newMeterEvent.trim(),
                    aggregation: newMeterAgg,
                    unit_key: newMeterUnit.trim() || "unit",
                  });
                  setNewMeterKey("");
                  setNewMeterName("");
                  setNewMeterEvent("");
                  toast.success("Usage meter saved");
                  await loadSnapshot();
                } catch (err) {
                  toast.error(err instanceof Error ? err.message : "Failed to save meter");
                }
              }}
            >
              <Input placeholder="meter_key" value={newMeterKey} onChange={(e) => setNewMeterKey(e.target.value)} required />
              <Input placeholder="Display Name" value={newMeterName} onChange={(e) => setNewMeterName(e.target.value)} required />
              <Input placeholder="event_name (e.g. api.request.billable)" value={newMeterEvent} onChange={(e) => setNewMeterEvent(e.target.value)} required />
              <div className="grid grid-cols-2 gap-1.5">
                <select value={newMeterAgg} onChange={(e) => setNewMeterAgg(e.target.value as UsageMeterRow["aggregation"])} className="h-10 rounded-md border bg-white px-2 text-xs">
                  <option value="count">COUNT</option>
                  <option value="sum">SUM</option>
                  <option value="max">MAX</option>
                  <option value="last">LAST</option>
                  <option value="unique_count">UNIQUE</option>
                  <option value="duration">DURATION</option>
                </select>
                <Input placeholder="unit" value={newMeterUnit} onChange={(e) => setNewMeterUnit(e.target.value)} />
              </div>
              <Button type="submit" size="sm" className="bg-[#002C66] text-white sm:col-span-2 text-xs">
                Register Meter
              </Button>
            </form>
            <div className="divide-y divide-[#111827]/[0.06] text-xs max-h-[380px] overflow-y-auto">
              {data.meters.map((m) => (
                <div key={m.id} className="py-2.5 flex items-center justify-between gap-2">
                  <div>
                    <p className="font-medium text-[#111827]">{m.display_name}</p>
                    <p className="font-mono text-[10px] text-[#6b7487]">
                      {m.meter_key} · event: {m.event_name}
                    </p>
                  </div>
                  <span className="rounded-full bg-orange-50 px-2 py-0.5 text-[10px] font-semibold uppercase text-[#c2410c]">
                    {m.aggregation} ({m.unit_key})
                  </span>
                </div>
              ))}
            </div>
          </div>
        </div>
      )}

      {/* TAB 4: SUBSCRIPTIONS & DUAL-PERSON APPROVAL QUEUE */}
      {tab === "subscriptions" && (
        <div className="grid lg:grid-cols-2 gap-5">
          <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
            <h4 className="text-sm font-semibold text-[#002C66]">Pinned Commercial Subscriptions ({data.subscriptions.length})</h4>
            {data.subscriptions.length === 0 ? (
              <p className="text-xs text-[#6b7487] py-6 text-center">No active commercial subscriptions pinned yet.</p>
            ) : (
              <div className="divide-y divide-[#111827]/[0.06] text-xs">
                {data.subscriptions.map((s) => (
                  <div key={s.id} className="py-3 flex items-center justify-between">
                    <div>
                      <p className="font-semibold text-[#111827]">{s.tenant_name}</p>
                      <p className="text-[11px] text-[#6b7487]">
                        {s.product_name} · v{s.version_number} ({s.provider})
                      </p>
                    </div>
                    <span className="rounded-full bg-emerald-50 px-2.5 py-0.5 text-[11px] font-semibold capitalize text-emerald-700">
                      {s.status}
                    </span>
                  </div>
                ))}
              </div>
            )}
          </div>

          <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
            <h4 className="text-sm font-semibold text-[#002C66]">Dual-Control Approval Queue ({data.approvals.length})</h4>
            {data.approvals.length === 0 ? (
              <p className="text-xs text-[#6b7487] py-6 text-center">No commercial approval requests logged yet.</p>
            ) : (
              <div className="divide-y divide-[#111827]/[0.06] text-xs">
                {data.approvals.map((a) => (
                  <div key={a.id} className="py-3 flex items-center justify-between gap-2">
                    <div>
                      <p className="font-semibold text-[#111827]">{a.approval_type} · {a.target_type}</p>
                      <p className="text-[11px] text-[#6b7487]">{a.reason}</p>
                    </div>
                    {a.status === "pending" ? (
                      <div className="flex gap-1.5">
                        <Button
                          size="sm"
                          className="h-7 bg-[#002C66] text-white text-[11px]"
                          onClick={async () => {
                            try {
                              await decideCommercialApproval(a.id, true, "Approved via Super Admin");
                              toast.success("Approval granted");
                              await loadSnapshot();
                            } catch (err) {
                              toast.error(err instanceof Error ? err.message : "Approval failed");
                            }
                          }}
                        >
                          Approve
                        </Button>
                        <Button
                          size="sm"
                          variant="outline"
                          className="h-7 text-[11px] text-red-600"
                          onClick={async () => {
                            try {
                              await decideCommercialApproval(a.id, false, "Rejected via Super Admin");
                              toast.info("Approval rejected");
                              await loadSnapshot();
                            } catch (err) {
                              toast.error(err instanceof Error ? err.message : "Rejection failed");
                            }
                          }}
                        >
                          Reject
                        </Button>
                      </div>
                    ) : (
                      <span className="rounded-full bg-[#f5f7fa] px-2.5 py-0.5 text-[10px] font-semibold uppercase text-[#475569]">
                        {a.status}
                      </span>
                    )}
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>
      )}

      {/* TAB 5: USAGE CONSOLE & ENTITLEMENT INSPECTOR */}
      {tab === "entitlements" && (
        <div className="grid lg:grid-cols-12 gap-5">
          <div className="lg:col-span-7 rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-4">
            <div>
              <h4 className="text-sm font-semibold text-[#002C66]">Explainable Entitlement & Quota Inspector</h4>
              <p className="text-xs text-[#6b7487]">
                Inspect authoritative server-side allow/deny precedence (Overrides → Contract → Subscription → Prepaid Credits).
              </p>
            </div>
            <div className="grid sm:grid-cols-3 gap-2">
              <select
                value={inspectTenantId}
                onChange={(e) => setInspectTenantId(e.target.value)}
                className="h-10 rounded-md border bg-[#f5f7fa] px-3 text-xs"
              >
                <option value="">Select Tenant Organization...</option>
                {data.tenants.map((t) => (
                  <option key={t.id} value={t.id}>{t.name} ({t.plan})</option>
                ))}
              </select>
              <select
                value={inspectFeatureKey}
                onChange={(e) => setInspectFeatureKey(e.target.value)}
                className="h-10 rounded-md border bg-[#f5f7fa] px-3 text-xs"
              >
                {data.features.map((f) => (
                  <option key={f.id} value={f.feature_key}>{f.display_name}</option>
                ))}
              </select>
              <Button className="bg-[#002C66] text-white text-xs" onClick={() => void handleInspectEntitlement()}>
                Inspect Server Entitlement
              </Button>
            </div>

            {entitlementResult && (
              <div className="rounded-lg border border-[#111827]/10 bg-[#f5f7fa] p-4 space-y-3 text-xs">
                <div className="flex items-center justify-between">
                  <span className="font-semibold text-[#002C66]">{entitlementResult.feature_key}</span>
                  <span
                    className={cn(
                      "rounded-full px-2.5 py-0.5 text-[11px] font-bold uppercase",
                      entitlementResult.allowed ? "bg-emerald-100 text-emerald-800" : "bg-red-100 text-red-700"
                    )}
                  >
                    {entitlementResult.allowed ? "ALLOWED" : "DENIED"}
                  </span>
                </div>
                <p className="text-[#475569]">{entitlementResult.reason} (source: <code className="font-mono">{entitlementResult.source}</code>)</p>
                <div className="grid grid-cols-2 sm:grid-cols-5 gap-2 pt-1">
                  {[
                    ["Included", entitlementResult.included_quantity],
                    ["Used", entitlementResult.used_quantity],
                    ["Reserved", entitlementResult.reserved_quantity],
                    ["Credits", entitlementResult.credit_balance],
                    ["Remaining", entitlementResult.remaining_quantity ?? "∞"],
                  ].map(([lbl, val]) => (
                    <div key={String(lbl)} className="rounded-md bg-white border border-[#111827]/[0.06] p-2.5">
                      <div className="text-[10px] text-[#6b7487]">{lbl}</div>
                      <div className="mt-0.5 text-sm font-bold text-[#002C66] tabular-nums">{String(val)}</div>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </div>

          <div className="lg:col-span-5 space-y-4">
            <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-2.5">
              <h5 className="text-xs font-semibold uppercase tracking-wider text-[#002C66] flex items-center gap-1.5">
                <Coins className="h-3.5 w-3.5 text-[#f97316]" /> Grant Prepaid Usage Credits (Separate from Money Wallet)
              </h5>
              <div className="grid grid-cols-3 gap-2">
                <Input type="number" min="1" value={creditQty} onChange={(e) => setCreditQty(e.target.value)} placeholder="Qty" />
                <Input className="col-span-2" value={creditReason} onChange={(e) => setCreditReason(e.target.value)} placeholder="Audit reason" />
              </div>
              <Button size="sm" className="w-full bg-[#f97316] hover:bg-[#ea580c] text-white text-xs" onClick={() => void handleGrantCredits()}>
                Grant Audited Credits
              </Button>
            </div>

            <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-2.5">
              <h5 className="text-xs font-semibold uppercase tracking-wider text-[#002C66]">
                Time-Boxed 30-Day Quota Override
              </h5>
              <div className="grid grid-cols-3 gap-2">
                <Input type="number" min="1" value={overrideLimit} onChange={(e) => setOverrideLimit(e.target.value)} placeholder="New Cap" />
                <Input className="col-span-2" value={overrideReason} onChange={(e) => setOverrideReason(e.target.value)} placeholder="Reason / Ticket" />
              </div>
              <Button size="sm" variant="outline" className="w-full text-xs" onClick={() => void handleCreateOverride()}>
                Apply Audited Override
              </Button>
            </div>
          </div>
        </div>
      )}

      {/* TAB 6: GST INVOICES, WEBHOOK INBOX & IMMUTABLE AUDIT */}
      {tab === "invoices" && (
        <div className="grid lg:grid-cols-2 gap-5">
          <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
            <h4 className="text-sm font-semibold text-[#002C66]">Commercial GST Invoices ({data.invoices.length})</h4>
            {data.invoices.length === 0 ? (
              <p className="text-xs text-[#6b7487] py-6 text-center">No commercial GST invoices generated yet.</p>
            ) : (
              <div className="divide-y divide-[#111827]/[0.06] text-xs">
                {data.invoices.map((inv) => (
                  <div key={inv.id} className="py-2.5 flex items-center justify-between">
                    <div>
                      <p className="font-mono font-semibold text-[#111827]">{inv.invoice_number}</p>
                      <p className="text-[11px] text-[#6b7487]">
                        FY {inv.financial_year} · Tax {formatMinorInr(inv.tax_minor)} · Total {formatMinorInr(inv.total_minor)}
                      </p>
                    </div>
                    <span className="rounded-full bg-[#f5f7fa] px-2.5 py-0.5 text-[10px] font-semibold uppercase text-[#002C66]">
                      {inv.status}
                    </span>
                  </div>
                ))}
              </div>
            )}
          </div>

          <div className="rounded-xl border border-[#111827]/[0.08] bg-white p-4 space-y-3">
            <h4 className="text-sm font-semibold text-[#002C66] flex items-center gap-1.5">
              <Webhook className="h-4 w-4 text-[#f97316]" /> Provider Webhook Inbox ({data.webhooks.length}) & Commercial Audit ({data.audit_events.length})
            </h4>
            <div className="divide-y divide-[#111827]/[0.06] text-xs max-h-[320px] overflow-y-auto">
              {data.audit_events.length === 0 ? (
                <p className="text-xs text-[#6b7487] py-6 text-center">No immutable commercial audit events logged yet.</p>
              ) : (
                data.audit_events.map((ae) => (
                  <div key={ae.id} className="py-2 flex items-start justify-between gap-2">
                    <div>
                      <p className="font-semibold text-[#111827]">{ae.action_key}</p>
                      <p className="text-[11px] text-[#6b7487]">{ae.entity_type} · {ae.reason || "No reason attached"}</p>
                    </div>
                    <span className="font-mono text-[10px] text-[#6b7487] whitespace-nowrap">
                      {new Date(ae.created_at).toLocaleString()}
                    </span>
                  </div>
                ))
              )}
            </div>
          </div>
        </div>
      )}
    </div>
  );
};
