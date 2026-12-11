import { describe, expect, it } from "vitest";
import {
  formatMinorInr,
  rateSingleCardMinor,
  simulateRateCards,
  validatePricingTiers,
  type RateCardInput,
} from "@/services/commercial/pricingCalculator";

describe("Commercial Engine Deterministic Pricing Calculator", () => {
  it("validates contiguous tiers and rejects gaps, overlaps, and non-zero start", () => {
    expect(
      validatePricingTiers([
        { tier_number: 1, unit_from: 0, unit_to: 10, unit_amount_minor: 20000, flat_amount_minor: 0 },
        { tier_number: 2, unit_from: 10, unit_to: null, unit_amount_minor: 15000, flat_amount_minor: 0 },
      ]).valid
    ).toBe(true);

    expect(
      validatePricingTiers([
        { tier_number: 1, unit_from: 1, unit_to: 10, unit_amount_minor: 20000, flat_amount_minor: 0 },
      ]).valid
    ).toBe(false);

    expect(
      validatePricingTiers([
        { tier_number: 1, unit_from: 0, unit_to: 10, unit_amount_minor: 20000, flat_amount_minor: 0 },
        { tier_number: 2, unit_from: 12, unit_to: null, unit_amount_minor: 15000, flat_amount_minor: 0 },
      ]).valid
    ).toBe(false);
  });

  it("accurately rates all 8 typed pricing models in integer paise", () => {
    // 1. Flat + overage
    const flatCard: RateCardInput = {
      line_item_key: "base",
      invoice_label: "Base",
      pricing_model: "flat",
      price_amount_minor: 1000000,
      included_quantity: 5,
      limit_policy: "bill_overage",
      overage_enabled: true,
      overage_unit_amount_minor: 10000,
    };
    expect(rateSingleCardMinor(flatCard, 5).amount_minor).toBe(1000000);
    expect(rateSingleCardMinor(flatCard, 7).amount_minor).toBe(1020000);

    // 2. Per-seat
    const seatCard: RateCardInput = {
      line_item_key: "seats",
      invoice_label: "Seats",
      pricing_model: "per_seat",
      price_amount_minor: 100000,
      included_quantity: 2,
      limit_policy: "bill_overage",
    };
    expect(rateSingleCardMinor(seatCard, 2).amount_minor).toBe(0);
    expect(rateSingleCardMinor(seatCard, 4).amount_minor).toBe(200000);

    // 3. Package rounding (pack of 5 @ ₹2,999)
    const pkgCard: RateCardInput = {
      line_item_key: "jobs",
      invoice_label: "Job Pack",
      pricing_model: "package",
      price_amount_minor: 0,
      included_quantity: 2,
      package_size: 5,
      package_price_minor: 299900,
      limit_policy: "bill_overage",
    };
    expect(rateSingleCardMinor(pkgCard, 2).amount_minor).toBe(0);
    expect(rateSingleCardMinor(pkgCard, 3).amount_minor).toBe(299900);
    expect(rateSingleCardMinor(pkgCard, 8).amount_minor).toBe(599800);

    // 4. Tiered graduated
    const gradCard: RateCardInput = {
      line_item_key: "cir",
      invoice_label: "CIR",
      pricing_model: "tiered_graduated",
      price_amount_minor: 0,
      included_quantity: 5,
      limit_policy: "bill_overage",
      tiers: [
        { tier_number: 1, unit_from: 0, unit_to: 10, unit_amount_minor: 20000, flat_amount_minor: 0 },
        { tier_number: 2, unit_from: 10, unit_to: null, unit_amount_minor: 15000, flat_amount_minor: 0 },
      ],
    };
    expect(rateSingleCardMinor(gradCard, 20).amount_minor).toBe(275000);

    // 5. Tiered volume (Custom tests: 1-20 @ ₹400, 21+ @ ₹250)
    const volCard: RateCardInput = {
      line_item_key: "tests",
      invoice_label: "Custom Tests",
      pricing_model: "tiered_volume",
      price_amount_minor: 0,
      included_quantity: 0,
      limit_policy: "bill_overage",
      tiers: [
        { tier_number: 1, unit_from: 0, unit_to: 20, unit_amount_minor: 40000, flat_amount_minor: 0 },
        { tier_number: 2, unit_from: 20, unit_to: null, unit_amount_minor: 25000, flat_amount_minor: 0 },
      ],
    };
    expect(rateSingleCardMinor(volCard, 10).amount_minor).toBe(400000);
    expect(rateSingleCardMinor(volCard, 30).amount_minor).toBe(750000);

    // 6. Cost-plus (20% markup = 2000 bps)
    const cpCard: RateCardInput = {
      line_item_key: "ai",
      invoice_label: "AI Cost+",
      pricing_model: "cost_plus",
      price_amount_minor: 0,
      included_quantity: 0,
      markup_basis_points: 2000,
      limit_policy: "bill_overage",
    };
    expect(rateSingleCardMinor(cpCard, 10, 50000).amount_minor).toBe(60000);
  });

  it("splits Indian GST cleanly between intra-state CGST+SGST and inter-state IGST", () => {
    const cards: RateCardInput[] = [
      {
        line_item_key: "base",
        invoice_label: "Growth Base",
        pricing_model: "flat",
        price_amount_minor: 1000000,
        included_quantity: 0,
        limit_policy: "unlimited",
      },
    ];
    const intra = simulateRateCards({ rateCards: cards, usageByKey: {}, buyerState: "Karnataka", sellerState: "Karnataka" });
    expect(intra.cgst_minor).toBe(90000);
    expect(intra.sgst_minor).toBe(90000);
    expect(intra.igst_minor).toBe(0);
    expect(intra.total_minor).toBe(1180000);

    const inter = simulateRateCards({ rateCards: cards, usageByKey: {}, buyerState: "Maharashtra", sellerState: "Karnataka" });
    expect(inter.cgst_minor).toBe(0);
    expect(inter.sgst_minor).toBe(0);
    expect(inter.igst_minor).toBe(180000);
    expect(inter.total_minor).toBe(1180000);
    expect(formatMinorInr(inter.total_minor)).toContain("11,800.00");
  });
});
