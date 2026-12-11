// Deterministic Client-Side Mirror of Postgres Commercial Rating Engine
// Uses integer minor units (paise for INR) throughout — never floating-point currency accumulation.

export type PricingModel =
  | "flat"
  | "per_unit"
  | "per_seat"
  | "tiered_graduated"
  | "tiered_volume"
  | "package"
  | "cost_plus"
  | "one_time";

export type LimitPolicy =
  | "hard_stop"
  | "soft_limit"
  | "bill_overage"
  | "grace_allowance"
  | "prepaid_only"
  | "unlimited";

export interface PricingTierInput {
  tier_number: number;
  unit_from: number;
  unit_to: number | null;
  unit_amount_minor: number;
  flat_amount_minor: number;
}

export interface RateCardInput {
  id?: string;
  line_item_key: string;
  feature_key?: string | null;
  invoice_label: string;
  pricing_model: PricingModel;
  price_amount_minor: number;
  setup_fee_minor?: number;
  unit_key?: string | null;
  included_quantity: number;
  hard_limit_quantity?: number | null;
  limit_policy: LimitPolicy;
  grace_quantity?: number;
  overage_enabled?: boolean;
  overage_unit_amount_minor?: number | null;
  package_size?: number | null;
  package_price_minor?: number | null;
  markup_basis_points?: number | null;
  tiers?: PricingTierInput[];
}

export interface TierValidationResult {
  valid: boolean;
  errors: string[];
}

export interface SimulationLineResult {
  line_item_key: string;
  feature_key: string | null;
  invoice_label: string;
  pricing_model: PricingModel;
  included_quantity: number;
  consumed_quantity: number;
  billable_quantity: number;
  limit_policy: LimitPolicy;
  amount_minor: number;
  breakdown: string;
}

export interface SimulationSummary {
  is_estimate: true;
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
  lines: SimulationLineResult[];
}

export function formatMinorInr(minor: number, currency = "INR"): string {
  const major = Number(minor || 0) / 100;
  if (currency.toUpperCase() === "INR") {
    return `₹${major.toLocaleString("en-IN", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
  }
  return `${currency.toUpperCase()} ${major.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
}

export function toMinorUnits(majorAmount: number): number {
  return Math.round(Number(majorAmount || 0) * 100);
}

export function validatePricingTiers(tiers: PricingTierInput[]): TierValidationResult {
  const errors: string[] = [];
  if (!Array.isArray(tiers) || tiers.length === 0) {
    return { valid: false, errors: ["At least one pricing tier is required."] };
  }
  const sorted = [...tiers].sort((a, b) => a.tier_number - b.tier_number);
  let prevTo: number | null = 0;

  for (let i = 0; i < sorted.length; i++) {
    const t = sorted[i];
    if (i === 0 && t.unit_from !== 0) {
      errors.push("Tier 1 must begin at unit_from = 0.");
    }
    if (i > 0 && prevTo === null) {
      errors.push(`Tier ${t.tier_number} appears after an open-ended tier.`);
    } else if (i > 0 && t.unit_from !== prevTo) {
      errors.push(`Tier ${t.tier_number} gap/overlap: expected unit_from = ${prevTo}, received ${t.unit_from}.`);
    }
    if (t.unit_to !== null && t.unit_to <= t.unit_from) {
      errors.push(`Tier ${t.tier_number} unit_to (${t.unit_to}) must exceed unit_from (${t.unit_from}).`);
    }
    if (t.unit_amount_minor < 0 || t.flat_amount_minor < 0) {
      errors.push(`Tier ${t.tier_number} amounts must be non-negative minor units.`);
    }
    prevTo = t.unit_to;
  }

  return { valid: errors.length === 0, errors };
}

export function rateSingleCardMinor(
  rc: RateCardInput,
  consumedQuantity: number,
  costMinor = 0
): { amount_minor: number; billable_quantity: number; breakdown: string } {
  const qty = Math.max(0, Number(consumedQuantity || 0));
  const included = Math.max(0, Number(rc.included_quantity || 0));
  const billable = Math.max(0, qty - included);
  const setup = Math.max(0, Math.round(rc.setup_fee_minor ?? 0));
  let total = 0;
  let breakdown = "";

  switch (rc.pricing_model) {
    case "flat": {
      total = Math.round(rc.price_amount_minor);
      breakdown = `Flat base ${formatMinorInr(total)}`;
      if (rc.overage_enabled && billable > 0 && (rc.overage_unit_amount_minor ?? 0) > 0) {
        const ov = Math.round(billable * Number(rc.overage_unit_amount_minor));
        total += ov;
        breakdown += ` + ${billable} overage × ${formatMinorInr(Number(rc.overage_unit_amount_minor))}`;
      }
      break;
    }
    case "one_time": {
      total = Math.round(rc.price_amount_minor);
      breakdown = `One-time charge ${formatMinorInr(total)}`;
      break;
    }
    case "per_seat": {
      total = Math.round(billable * rc.price_amount_minor);
      breakdown = `${qty} seats (${included} incl., ${billable} billable × ${formatMinorInr(rc.price_amount_minor)})`;
      break;
    }
    case "per_unit": {
      const unitPrice = rc.overage_unit_amount_minor ?? rc.price_amount_minor;
      total = Math.round(billable * unitPrice);
      breakdown = `${billable} billable units × ${formatMinorInr(unitPrice)} (${included} included)`;
      break;
    }
    case "package": {
      const pkgSize = Number(rc.package_size || 1);
      const pkgPrice = Number(rc.package_price_minor || 0);
      if (billable > 0 && pkgSize > 0) {
        const pkgs = Math.ceil(billable / pkgSize);
        total = Math.round(pkgs * pkgPrice);
        breakdown = `ceil(${billable}/${pkgSize}) = ${pkgs} pkg(s) × ${formatMinorInr(pkgPrice)}`;
      } else {
        breakdown = `0 billable units (${included} included)`;
      }
      break;
    }
    case "cost_plus": {
      const bps = Number(rc.markup_basis_points || 0);
      total = Math.round((Math.max(0, costMinor) * (10000 + bps)) / 10000);
      breakdown = `Cost ${formatMinorInr(costMinor)} + ${(bps / 100).toFixed(2)}% markup`;
      break;
    }
    case "tiered_graduated": {
      const tiers = [...(rc.tiers ?? [])].sort((a, b) => a.tier_number - b.tier_number);
      const parts: string[] = [];
      for (const t of tiers) {
        if (billable > t.unit_from) {
          const upper = t.unit_to === null ? billable : Math.min(billable, t.unit_to);
          const units = Math.max(0, upper - t.unit_from);
          if (units > 0) {
            const sub = Math.round(t.flat_amount_minor) + Math.round(units * t.unit_amount_minor);
            total += sub;
            parts.push(`T${t.tier_number}: ${units}×${formatMinorInr(t.unit_amount_minor)}`);
          }
        }
      }
      breakdown = parts.length ? parts.join(" + ") : "0 billable units";
      break;
    }
    case "tiered_volume": {
      const tiers = [...(rc.tiers ?? [])].sort((a, b) => a.tier_number - b.tier_number);
      if (billable > 0 && tiers.length > 0) {
        const matched =
          tiers.find((t) => billable > t.unit_from && (t.unit_to === null || billable <= t.unit_to)) ??
          tiers[tiers.length - 1];
        total = Math.round(matched.flat_amount_minor) + Math.round(billable * matched.unit_amount_minor);
        breakdown = `Volume T${matched.tier_number}: ${billable} × ${formatMinorInr(matched.unit_amount_minor)}`;
      } else {
        breakdown = "0 billable units";
      }
      break;
    }
  }

  if (setup > 0) {
    total += setup;
    breakdown += ` + setup ${formatMinorInr(setup)}`;
  }

  return { amount_minor: total, billable_quantity: billable, breakdown };
}

export function simulateRateCards(params: {
  rateCards: RateCardInput[];
  usageByKey: Record<string, number>;
  costsByKey?: Record<string, number>;
  seats?: number;
  currency?: string;
  discountMinor?: number;
  gstRate?: number;
  buyerState?: string;
  sellerState?: string;
}): SimulationSummary {
  const {
    rateCards,
    usageByKey,
    costsByKey = {},
    seats = 1,
    currency = "INR",
    discountMinor = 0,
    gstRate = 18,
    buyerState = "Karnataka",
    sellerState = "Karnataka",
  } = params;

  let subtotal = 0;
  const lines: SimulationLineResult[] = rateCards.map((rc) => {
    const lookupKey = rc.feature_key || rc.line_item_key;
    const consumed =
      rc.pricing_model === "per_seat"
        ? (usageByKey[lookupKey] ?? seats)
        : rc.pricing_model === "flat" || rc.pricing_model === "one_time"
          ? (usageByKey[lookupKey] ?? 1)
          : (usageByKey[lookupKey] ?? 0);
    const cost = costsByKey[lookupKey] ?? 0;
    const rated = rateSingleCardMinor(rc, consumed, cost);
    subtotal += rated.amount_minor;
    return {
      line_item_key: rc.line_item_key,
      feature_key: rc.feature_key ?? null,
      invoice_label: rc.invoice_label,
      pricing_model: rc.pricing_model,
      included_quantity: rc.included_quantity,
      consumed_quantity: consumed,
      billable_quantity: rated.billable_quantity,
      limit_policy: rc.limit_policy,
      amount_minor: rated.amount_minor,
      breakdown: rated.breakdown,
    };
  });

  const discount = Math.min(Math.max(0, Math.round(discountMinor)), subtotal);
  const taxable = subtotal - discount;
  const tax = Math.round((taxable * gstRate) / 100);
  const intraState =
    buyerState.trim().toLowerCase() === sellerState.trim().toLowerCase();
  const cgst = intraState ? Math.floor(tax / 2) : 0;
  const sgst = intraState ? tax - cgst : 0;
  const igst = intraState ? 0 : tax;

  return {
    is_estimate: true,
    currency,
    subtotal_minor: subtotal,
    discount_minor: discount,
    taxable_minor: taxable,
    gst_rate: gstRate,
    cgst_minor: cgst,
    sgst_minor: sgst,
    igst_minor: igst,
    tax_minor: tax,
    total_minor: taxable + tax,
    lines,
  };
}
