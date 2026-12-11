// Payment Gateway Edge Function — Provider-Adapter Pattern + Durable Webhook Inbox
// Preserves Razorpay checkout & webhooks while supporting Commercial Invoices,
// full subscription/refund webhook events, idempotent dedupe, and safe metadata merge.
// Secrets: RAZORPAY_KEY_ID, RAZORPAY_KEY_SECRET, RAZORPAY_WEBHOOK_SECRET
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";
import { getCorsHeaders, handleCors } from "../_shared/cors.ts";
import { RazorpayAdapter } from "./adapter.ts";

const json = (body: unknown, status = 200, req?: Request) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...getCorsHeaders(req), "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  const corsResponse = handleCors(req);
  if (corsResponse) return corsResponse;

  const url = new URL(req.url);
  const action = url.searchParams.get("action");
  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const admin = createClient(supabaseUrl, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const keyId = Deno.env.get("RAZORPAY_KEY_ID") ?? "";
  const keySecret = Deno.env.get("RAZORPAY_KEY_SECRET") ?? "";
  const webhookSecret = Deno.env.get("RAZORPAY_WEBHOOK_SECRET") ?? "";
  const adapter = new RazorpayAdapter(keyId, keySecret, webhookSecret);

  try {
    // ---- Durable Idempotent Webhook Handler (no user JWT; HMAC verified) ----
    if (action === "webhook") {
      const raw = await req.text();
      const { verified, event } = await adapter.verifyAndNormalizeWebhook(raw, req.headers);
      if (!verified || !event) {
        return json({ error: "Invalid signature" }, 401, req);
      }

      // 1. Record into durable billing_webhook_inbox (dedupes replays & retries)
      const { data: inbox, error: inboxErr } = await admin.rpc("ingest_billing_webhook", {
        p_provider: event.provider,
        p_provider_event_id: event.providerEventId,
        p_event_type: event.eventType,
        p_payload: event.rawPayload,
        p_signature_verified: true,
      });
      if (inboxErr) return json({ error: inboxErr.message }, 500, req);
      if (inbox?.duplicate) {
        return json({ received: true, duplicate: true, inboxId: inbox.inbox_id }, 200, req);
      }

      const inboxId = inbox?.inbox_id as string;
      try {
        // 2. Process payment capture / order paid
        if (event.eventType === "payment.captured" || event.eventType === "order.paid") {
          if (event.gatewayOrderId) {
            const { data: order } = await admin
              .from("payment_orders")
              .select("id, total_amount, metadata")
              .eq("gateway", "razorpay")
              .eq("gateway_order_id", event.gatewayOrderId)
              .maybeSingle();

            if (order) {
              if (
                event.amountMinor !== null &&
                event.amountMinor !== undefined &&
                Math.round(Number(order.total_amount) * 100) !== Number(event.amountMinor)
              ) {
                const mergedMeta = {
                  ...((order.metadata as Record<string, unknown>) ?? {}),
                  reason: "amount_mismatch",
                  expected_minor: Math.round(Number(order.total_amount) * 100),
                  received_minor: event.amountMinor,
                };
                await admin
                  .from("payment_orders")
                  .update({ status: "failed", metadata: mergedMeta })
                  .eq("id", order.id);
                await admin.rpc("mark_billing_webhook_status", {
                  p_inbox_id: inboxId,
                  p_status: "failed",
                  p_error: "Amount mismatch",
                });
                return json({ error: "Amount mismatch" }, 400, req);
              }

              const { error: fulfillErr } = await admin.rpc("fulfill_payment_order", {
                p_order: order.id,
                p_payment_id: event.gatewayPaymentId ?? null,
              });
              if (fulfillErr) throw fulfillErr;

              // Link commercial invoice automatically if this order settles a commercial invoice
              const commercialInvoiceId = (order.metadata as Record<string, unknown> | null)
                ?.commercial_invoice_id as string | undefined;
              if (commercialInvoiceId) {
                const { error: reconErr } = await admin.rpc("apply_payment_order_to_invoice", {
                  p_invoice_id: commercialInvoiceId,
                  p_payment_order_id: order.id,
                });
                if (reconErr) throw reconErr;
              }
            }
          }
        } else if (event.eventType === "payment.failed" && event.gatewayOrderId) {
          const { data: order } = await admin
            .from("payment_orders")
            .select("id, metadata")
            .eq("gateway", "razorpay")
            .eq("gateway_order_id", event.gatewayOrderId)
            .maybeSingle();
          if (order) {
            await admin
              .from("payment_orders")
              .update({
                status: "failed",
                metadata: {
                  ...((order.metadata as Record<string, unknown>) ?? {}),
                  last_webhook_event: event.eventType,
                  failed_at: new Date().toISOString(),
                },
              })
              .eq("id", order.id);
          }
        } else if (
          (event.eventType === "subscription.halted" || event.eventType === "subscription.cancelled") &&
          event.gatewaySubscriptionId
        ) {
          const { data: sub } = await admin
            .from("commercial_subscriptions")
            .select("id")
            .eq("provider", "razorpay")
            .eq("provider_subscription_id", event.gatewaySubscriptionId)
            .maybeSingle();
          if (sub) {
            await admin.rpc("transition_subscription_status", {
              p_subscription_id: sub.id,
              p_new_status: event.eventType === "subscription.halted" ? "past_due" : "cancelled",
              p_reason: `Razorpay webhook: ${event.eventType}`,
            });
          }
        } else if (
          (event.eventType === "subscription.activated" || event.eventType === "subscription.charged") &&
          event.gatewaySubscriptionId
        ) {
          const { data: sub } = await admin
            .from("commercial_subscriptions")
            .select("id")
            .eq("provider", "razorpay")
            .eq("provider_subscription_id", event.gatewaySubscriptionId)
            .maybeSingle();
          if (sub) {
            await admin.rpc("transition_subscription_status", {
              p_subscription_id: sub.id,
              p_new_status: "active",
              p_reason: `Razorpay webhook: ${event.eventType}`,
            });
          }
        }

        await admin.rpc("mark_billing_webhook_status", {
          p_inbox_id: inboxId,
          p_status: "processed",
          p_error: null,
        });
        return json({ received: true, inboxId }, 200, req);
      } catch (procErr) {
        const msg = procErr instanceof Error ? procErr.message : String(procErr);
        await admin.rpc("mark_billing_webhook_status", {
          p_inbox_id: inboxId,
          p_status: "failed",
          p_error: msg,
        });
        return json({ error: msg }, 500, req);
      }
    }

    // ---- User-Authenticated Actions ----
    const authHeader = req.headers.get("Authorization") ?? "";
    const userClient = createClient(supabaseUrl, Deno.env.get("SUPABASE_ANON_KEY")!, {
      global: { headers: { Authorization: authHeader } },
    });
    const { data: userData } = await userClient.auth.getUser();
    if (!userData?.user) return json({ error: "Unauthorized" }, 401, req);
    const body = await req.json().catch(() => ({}));

    if (action === "create") {
      if (!keyId || !keySecret) return json({ error: "Payments are not configured" }, 503, req);
      const { data: order, error } = await userClient
        .from("payment_orders")
        .select("*")
        .eq("id", body.orderId)
        .single();
      if (error || !order) return json({ error: "Order not found" }, 404, req);
      if (order.status === "entitled") return json({ alreadyPaid: true, order }, 200, req);
      if (Number(order.total_amount) <= 0) return json({ error: "Nothing to pay" }, 400, req);

      let gatewayOrderId = order.gateway_order_id as string | null;
      const amountMinor = Math.round(Number(order.total_amount) * 100);
      if (!gatewayOrderId) {
        const gw = await adapter.createOrder({
          orderId: order.id,
          amountMinor,
          currency: order.currency,
          userId: order.user_id,
          tenantId: order.tenant_id,
          itemType: order.item_type,
        });
        gatewayOrderId = gw.gatewayOrderId;
        await admin
          .from("payment_orders")
          .update({ gateway: "razorpay", gateway_order_id: gatewayOrderId, status: "authorized" })
          .eq("id", order.id);
      }
      return json(
        { keyId, gatewayOrderId, amount: amountMinor, currency: order.currency, orderId: order.id },
        200,
        req
      );
    }

    if (action === "verify") {
      if (!keySecret) return json({ error: "Payments are not configured" }, 503, req);
      const { orderId, razorpay_order_id, razorpay_payment_id, razorpay_signature } = body;
      const { data: order } = await userClient
        .from("payment_orders")
        .select("id, gateway_order_id, metadata")
        .eq("id", orderId)
        .single();
      if (!order || order.gateway_order_id !== razorpay_order_id) {
        return json({ error: "Order mismatch" }, 400, req);
      }
      const validSig = await adapter.verifyCheckoutSignature({
        gatewayOrderId: razorpay_order_id,
        gatewayPaymentId: razorpay_payment_id,
        signature: razorpay_signature,
      });
      if (!validSig) return json({ error: "Invalid payment signature" }, 400, req);

      const { data, error } = await admin.rpc("fulfill_payment_order", {
        p_order: order.id,
        p_payment_id: razorpay_payment_id,
      });
      if (error) return json({ error: error.message }, 500, req);

      const commercialInvoiceId = (order.metadata as Record<string, unknown> | null)
        ?.commercial_invoice_id as string | undefined;
      if (commercialInvoiceId) {
        const { error: reconErr } = await admin.rpc("apply_payment_order_to_invoice", {
          p_invoice_id: commercialInvoiceId,
          p_payment_order_id: order.id,
        });
        if (reconErr) return json({ error: `Payment captured but invoice reconciliation failed: ${reconErr.message}` }, 500, req);
      }
      return json({ order: data }, 200, req);
    }

    return json({ error: "Unknown action" }, 400, req);
  } catch (e) {
    return json({ error: (e as Error).message }, 500, req);
  }
});
