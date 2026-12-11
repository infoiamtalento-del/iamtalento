// Provider-neutral Payment Adapter Interface (Razorpay Live + Stripe Ready)
// Keeps gateway-specific identifiers and crypto out of domain billing logic.

export interface GatewayOrderInput {
  orderId: string;
  amountMinor: number;
  currency: string;
  userId: string;
  tenantId?: string | null;
  itemType: string;
}

export interface GatewayOrderResult {
  provider: "razorpay" | "stripe";
  gatewayOrderId: string;
  publicKey: string;
  amountMinor: number;
  currency: string;
}

export interface NormalizedWebhookEvent {
  provider: "razorpay" | "stripe";
  providerEventId: string;
  eventType: string;
  gatewayOrderId?: string | null;
  gatewayPaymentId?: string | null;
  gatewaySubscriptionId?: string | null;
  amountMinor?: number | null;
  rawPayload: Record<string, unknown>;
}

export interface PaymentProviderAdapter {
  readonly provider: "razorpay" | "stripe";
  createOrder(input: GatewayOrderInput): Promise<GatewayOrderResult>;
  verifyCheckoutSignature(params: {
    gatewayOrderId: string;
    gatewayPaymentId: string;
    signature: string;
  }): Promise<boolean>;
  verifyAndNormalizeWebhook(
    rawBody: string,
    headers: Headers
  ): Promise<{ verified: boolean; event?: NormalizedWebhookEvent }>;
  refundPayment(params: {
    gatewayPaymentId: string;
    amountMinor?: number;
    reason?: string;
  }): Promise<{ refundId: string; status: string }>;
}

const enc = new TextEncoder();

export async function hmacSha256Hex(secret: string, message: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const sig = await crypto.subtle.sign("HMAC", key, enc.encode(message));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length || a.length === 0) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

export class RazorpayAdapter implements PaymentProviderAdapter {
  readonly provider = "razorpay" as const;

  constructor(
    private readonly keyId: string,
    private readonly keySecret: string,
    private readonly webhookSecret: string
  ) {}

  async createOrder(input: GatewayOrderInput): Promise<GatewayOrderResult> {
    if (!this.keyId || !this.keySecret) {
      throw new Error("Razorpay credentials are not configured");
    }
    const rp = await fetch("https://api.razorpay.com/v1/orders", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: "Basic " + btoa(`${this.keyId}:${this.keySecret}`),
      },
      body: JSON.stringify({
        amount: input.amountMinor,
        currency: input.currency,
        receipt: input.orderId,
        notes: {
          order_id: input.orderId,
          user_id: input.userId,
          tenant_id: input.tenantId ?? "",
          item_type: input.itemType,
        },
      }),
    });
    const created = await rp.json();
    if (!rp.ok) {
      throw new Error(created?.error?.description ?? "Razorpay gateway error");
    }
    return {
      provider: "razorpay",
      gatewayOrderId: String(created.id),
      publicKey: this.keyId,
      amountMinor: input.amountMinor,
      currency: input.currency,
    };
  }

  async verifyCheckoutSignature(params: {
    gatewayOrderId: string;
    gatewayPaymentId: string;
    signature: string;
  }): Promise<boolean> {
    if (!this.keySecret) return false;
    const expected = await hmacSha256Hex(
      this.keySecret,
      `${params.gatewayOrderId}|${params.gatewayPaymentId}`
    );
    return safeEqual(expected, String(params.signature ?? ""));
  }

  async verifyAndNormalizeWebhook(
    rawBody: string,
    headers: Headers
  ): Promise<{ verified: boolean; event?: NormalizedWebhookEvent }> {
    const given = headers.get("x-razorpay-signature") ?? "";
    if (!this.webhookSecret || !safeEqual(await hmacSha256Hex(this.webhookSecret, rawBody), given)) {
      return { verified: false };
    }
    const parsed = JSON.parse(rawBody) as Record<string, any>;
    const payment = parsed?.payload?.payment?.entity;
    const order = parsed?.payload?.order?.entity;
    const sub = parsed?.payload?.subscription?.entity;
    const refund = parsed?.payload?.refund?.entity;

    const headerEventId = headers.get("x-razorpay-event-id");
    const fallbackEventId =
      headerEventId ||
      [parsed.event, payment?.id, order?.id, sub?.id, refund?.id, parsed.created_at]
        .filter(Boolean)
        .join(":");

    return {
      verified: true,
      event: {
        provider: "razorpay",
        providerEventId: fallbackEventId || (await hmacSha256Hex("evt", rawBody)).slice(0, 32),
        eventType: String(parsed.event ?? "unknown"),
        gatewayOrderId: payment?.order_id ?? order?.id ?? null,
        gatewayPaymentId: payment?.id ?? refund?.payment_id ?? null,
        gatewaySubscriptionId: sub?.id ?? null,
        amountMinor:
          typeof payment?.amount === "number"
            ? payment.amount
            : typeof refund?.amount === "number"
              ? refund.amount
              : null,
        rawPayload: parsed,
      },
    };
  }

  async refundPayment(params: {
    gatewayPaymentId: string;
    amountMinor?: number;
    reason?: string;
  }): Promise<{ refundId: string; status: string }> {
    if (!this.keyId || !this.keySecret) {
      throw new Error("Razorpay credentials are not configured");
    }
    const resp = await fetch(
      `https://api.razorpay.com/v1/payments/${encodeURIComponent(params.gatewayPaymentId)}/refund`,
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Basic " + btoa(`${this.keyId}:${this.keySecret}`),
        },
        body: JSON.stringify({
          ...(params.amountMinor ? { amount: params.amountMinor } : {}),
          notes: params.reason ? { reason: params.reason } : undefined,
        }),
      }
    );
    const data = await resp.json();
    if (!resp.ok) {
      throw new Error(data?.error?.description ?? "Razorpay refund failed");
    }
    return { refundId: String(data.id), status: String(data.status ?? "processed") };
  }
}

export class StripeAdapter implements PaymentProviderAdapter {
  readonly provider = "stripe" as const;

  async createOrder(_input: GatewayOrderInput): Promise<GatewayOrderResult> {
    throw new Error("Stripe adapter is registered behind PaymentProviderAdapter; configure STRIPE_SECRET_KEY in Phase 4B to enable.");
  }
  async verifyCheckoutSignature(): Promise<boolean> {
    return false;
  }
  async verifyAndNormalizeWebhook(): Promise<{ verified: boolean }> {
    return { verified: false };
  }
  async refundPayment(): Promise<{ refundId: string; status: string }> {
    throw new Error("Stripe refund adapter not yet enabled.");
  }
}
