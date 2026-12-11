import React, { useCallback, useEffect, useState } from "react";
import {
  AlertTriangle,
  Building2,
  Coins,
  Download,
  FileText,
  Gauge,
  RefreshCw,
  ShieldCheck,
  Sparkles,
  Wallet,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { useAuth } from "@/providers/AuthProvider";
import {
  createCommercialCheckoutOrder,
  createCommercialSubscription,
  downloadCommercialInvoice,
  fetchPublishedCatalog,
  fetchTenantCommercialOverview,
  type PublishedCatalogItem,
  type TenantCommercialOverview,
} from "@/services/commercial/commercialService";
import { formatMinorInr } from "@/services/commercial/pricingCalculator";
import "./employer-workspace.css";

interface Props {
  onToast: (message: string) => void;
}

export const ProEmployerCommercialBilling: React.FC<Props> = ({ onToast }) => {
  const { activeTenant, memberships, setActiveTenantId } = useAuth();
  const [loading, setLoading] = useState(true);
  const [overview, setOverview] = useState<TenantCommercialOverview | null>(null);
  const [catalog, setCatalog] = useState<PublishedCatalogItem[]>([]);
  const [downloadingId, setDownloadingId] = useState<string | null>(null);
  const [busyOfferingId, setBusyOfferingId] = useState<string | null>(null);
  const [payingInvoiceId, setPayingInvoiceId] = useState<string | null>(null);

  const handleSelectOffering = async (item: PublishedCatalogItem) => {
    const tenantId = overview?.tenant_id ?? activeTenant?.id;
    if (!tenantId) {
      onToast("Select an active organization workspace first.");
      return;
    }
    if (item.product_type !== "plan") {
      onToast(`Request logged for ${item.display_name} (v${item.version_number}). Add-ons & credit packs activate on invoice checkout.`);
      return;
    }
    setBusyOfferingId(item.version_id);
    try {
      const sub = await createCommercialSubscription({
        tenantId,
        productVersionId: item.version_id,
        provider: "razorpay",
      });
      onToast(
        sub.status === "active"
          ? `${item.display_name} (v${item.version_number}) activated for your workspace.`
          : `${item.display_name} (v${item.version_number}) queued as pending — complete payment on the finalized invoice to activate.`
      );
      await load();
    } catch (err) {
      onToast(err instanceof Error ? err.message : "Could not select offering");
    } finally {
      setBusyOfferingId(null);
    }
  };

  const handlePayInvoice = async (invoiceId: string, invoiceNumber: string) => {
    setPayingInvoiceId(invoiceId);
    try {
      const order = await createCommercialCheckoutOrder({
        invoiceId,
        gateway: "razorpay",
        idempotencyKey: `ui-${invoiceId}`,
      });
      onToast(`Checkout order ${order.id.slice(0, 8)} ready for ${invoiceNumber} (${order.currency} ${order.total_amount}).`);
      await load();
    } catch (err) {
      onToast(err instanceof Error ? err.message : "Could not initiate invoice checkout");
    } finally {
      setPayingInvoiceId(null);
    }
  };

  const load = useCallback(async () => {
    setLoading(true);
    const [ov, cat] = await Promise.all([
      fetchTenantCommercialOverview(activeTenant?.id ?? null),
      fetchPublishedCatalog("employer"),
    ]);
    setOverview(ov);
    setCatalog(cat);
    setLoading(false);
  }, [activeTenant?.id]);

  useEffect(() => {
    void load();
  }, [load]);

  const handleDownloadInvoice = async (invoiceId: string) => {
    setDownloadingId(invoiceId);
    try {
      const res = await downloadCommercialInvoice(invoiceId);
      if (res.signedUrl) {
        window.open(res.signedUrl, "_blank", "noopener,noreferrer");
      } else if (res.html) {
        const blob = new Blob([res.html], { type: "text/html;charset=utf-8" });
        const url = URL.createObjectURL(blob);
        window.open(url, "_blank", "noopener,noreferrer");
        window.setTimeout(() => URL.revokeObjectURL(url), 60_000);
      }
      onToast(`Opened GST Invoice ${res.invoiceNumber}`);
    } catch (err) {
      onToast(err instanceof Error ? err.message : "Could not download invoice");
    } finally {
      setDownloadingId(null);
    }
  };

  if (loading && !overview) {
    return (
      <div className="employer-workspace rounded-2xl border border-border bg-card p-8 text-center text-sm text-muted-foreground">
        Loading organization subscription, live quotas & GST invoices...
      </div>
    );
  }

  return (
    <div className="employer-workspace space-y-6">
      <header className="flex flex-wrap items-start justify-between gap-4">
        <div>
          <p className="text-[11px] font-bold uppercase tracking-[0.14em] text-muted-foreground">
            Organization Commercial Control
          </p>
          <h1 className="workspace-heading font-display">Subscription, Quotas &amp; GST Invoices</h1>
          <p className="workspace-description">
            Real-time plan entitlements, included vs. consumed usage, prepaid credits, organization wallet, and GST tax invoices.
          </p>
        </div>

        <div className="flex items-center gap-2">
          {memberships.length > 1 && (
            <select
              value={activeTenant?.id ?? ""}
              onChange={(e) => setActiveTenantId(e.target.value)}
              className="h-9 rounded-lg border border-border bg-card px-3 text-xs font-medium"
              aria-label="Switch organization workspace"
            >
              {memberships.map((m) => (
                <option key={m.id} value={m.id}>
                  {m.name || m.id} ({m.role})
                </option>
              ))}
            </select>
          )}
          <Button size="sm" variant="outline" onClick={() => void load()} className="gap-1.5 text-xs">
            <RefreshCw className="h-3.5 w-3.5" /> Refresh
          </Button>
        </div>
      </header>

      {/* Top Commercial Cards */}
      <div className="grid gap-4 md:grid-cols-3">
        <section className="rounded-2xl border border-[#002C66]/15 bg-[#002C66] p-5 text-white">
          <div className="flex items-center justify-between">
            <span className="text-[11px] font-semibold uppercase tracking-wider text-white/75">Current Plan</span>
            <ShieldCheck className="h-4 w-4 text-[#f97316]" />
          </div>
          <p className="mt-2 text-xl font-bold">
            {overview?.subscription
              ? `${overview.subscription.product_name} (v${overview.subscription.version_number})`
              : `${(overview?.billing_profile?.plan || "free").toUpperCase()} Workspace`}
          </p>
          <p className="mt-1 text-xs text-white/80">
            {overview?.subscription
              ? `Status: ${overview.subscription.status} · Renews ${new Date(overview.subscription.current_period_end).toLocaleDateString("en-IN")}`
              : "Standard Free Tier · Upgrade or add credit packs below"}
          </p>
        </section>

        <section className="rounded-2xl border border-border bg-card p-5">
          <div className="flex items-center justify-between">
            <span className="text-[11px] font-semibold uppercase tracking-wider text-muted-foreground">
              Organization Money Wallet
            </span>
            <Wallet className="h-4 w-4 text-primary" />
          </div>
          <p className="mt-2 text-2xl font-bold tabular-nums text-foreground">
            ₹{Number(overview?.wallet?.balance_inr ?? 0).toLocaleString("en-IN", { minimumFractionDigits: 2 })}
          </p>
          <p className="mt-1 text-xs text-muted-foreground">
            Monetary INR balance (strictly separate from prepaid feature usage credits)
          </p>
        </section>

        <section className="rounded-2xl border border-border bg-card p-5">
          <div className="flex items-center justify-between">
            <span className="text-[11px] font-semibold uppercase tracking-wider text-muted-foreground">
              GST Billing Profile
            </span>
            <Building2 className="h-4 w-4 text-primary" />
          </div>
          <p className="mt-2 text-base font-bold text-foreground">
            {overview?.billing_profile?.name || activeTenant?.name || "Employer Organization"}
          </p>
          <p className="mt-1 text-xs text-muted-foreground">
            GSTIN: {overview?.billing_profile?.gstin || "Not provided"} · State:{" "}
            {overview?.billing_profile?.billing_state || "India"}
          </p>
        </section>
      </div>

      {/* Live Quotas & Usage Utilization */}
      <section className="rounded-2xl border border-border bg-card p-5 space-y-4">
        <div className="flex items-center justify-between">
          <div>
            <h2 className="text-base font-bold text-foreground flex items-center gap-2">
              <Gauge className="h-4 w-4 text-primary" /> Included Quotas, Reserved Locks &amp; Prepaid Credits
            </h2>
            <p className="text-xs text-muted-foreground">
              Server-enforced usage balances for the active billing period. Alerts trigger at 50%, 80%, 90% and 100%.
            </p>
          </div>
        </div>

        <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
          {(overview?.quotas ?? []).map((q) => {
            const consumed = Number(q.used_quantity ?? 0) + Number(q.reserved_quantity ?? 0);
            const totalPool =
              q.remaining_quantity === null
                ? 0
                : Math.max(Number(q.hard_limit_quantity ?? q.included_quantity ?? 0), consumed + Number(q.remaining_quantity ?? 0));
            const pct = totalPool > 0 ? Math.min(100, Math.round((consumed / totalPool) * 100)) : 0;
            const highAlert = totalPool > 0 && pct >= 80;
            return (
              <div key={q.feature_key} className="rounded-xl border border-border bg-background p-4 space-y-2.5">
                <div className="flex items-start justify-between gap-2">
                  <div>
                    <p className="text-xs font-bold text-foreground">{q.display_name || q.feature_key}</p>
                    <p className="text-[11px] text-muted-foreground capitalize">{q.limit_policy.replace("_", " ")}</p>
                  </div>
                  {highAlert && (
                    <span className="inline-flex items-center gap-1 rounded-full bg-amber-100 px-2 py-0.5 text-[10px] font-bold text-amber-800">
                      <AlertTriangle className="h-3 w-3" /> {pct}%
                    </span>
                  )}
                </div>

                <div className="h-2 w-full rounded-full bg-muted overflow-hidden">
                  <div
                    className={cn(
                      "h-full rounded-full transition-all",
                      pct >= 100 ? "bg-destructive" : pct >= 80 ? "bg-[#f97316]" : "bg-[#002C66]"
                    )}
                    style={{ width: `${pct}%` }}
                  />
                </div>

                <div className="grid grid-cols-3 gap-1 text-[11px] tabular-nums">
                  <div>
                    <span className="text-muted-foreground block">Used</span>
                    <span className="font-semibold">{q.used_quantity}</span>
                  </div>
                  <div>
                    <span className="text-muted-foreground block">Credits</span>
                    <span className="font-semibold text-[#f97316]">{q.credit_balance}</span>
                  </div>
                  <div>
                    <span className="text-muted-foreground block">Remaining</span>
                    <span className="font-semibold">{q.remaining_quantity === null ? "∞" : q.remaining_quantity}</span>
                  </div>
                </div>
              </div>
            );
          })}
        </div>
      </section>

      {/* Self-Serve Published Plans & Credit Packs */}
      {catalog.length > 0 && (
        <section className="rounded-2xl border border-border bg-card p-5 space-y-4">
          <div className="flex items-center gap-2">
            <Sparkles className="h-4 w-4 text-[#f97316]" />
            <h2 className="text-base font-bold text-foreground">Published Plans, Add-ons &amp; Credit Packs</h2>
          </div>
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
            {catalog.map((item) => {
              const primaryCard = Array.isArray(item.rate_cards) ? item.rate_cards[0] : null;
              return (
                <div key={item.version_id} className="rounded-xl border border-border bg-background p-4 flex flex-col justify-between gap-3">
                  <div>
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-xs font-bold text-[#002C66]">{item.display_name}</span>
                      <span className="rounded-full bg-muted px-2 py-0.5 text-[10px] font-semibold uppercase">
                        v{item.version_number}
                      </span>
                    </div>
                    <p className="mt-1 text-xs text-muted-foreground">{item.description}</p>
                    {primaryCard && (
                      <p className="mt-2 text-lg font-bold text-foreground tabular-nums">
                        {primaryCard.pricing_model === "package"
                          ? `${formatMinorInr(primaryCard.package_price_minor ?? 0, item.currency)}`
                          : formatMinorInr(primaryCard.price_amount_minor, item.currency)}
                        <span className="text-xs font-normal text-muted-foreground">
                          {primaryCard.pricing_model === "package" && primaryCard.package_size
                            ? ` / pack of ${primaryCard.package_size}`
                            : ` / ${item.billing_interval}`}
                        </span>
                      </p>
                    )}
                  </div>
                  <Button
                    size="sm"
                    disabled={busyOfferingId === item.version_id}
                    className="w-full bg-[#002C66] hover:bg-[#002250] text-white text-xs gap-1.5"
                    onClick={() => void handleSelectOffering(item)}
                  >
                    <Coins className="h-3.5 w-3.5" />
                    {busyOfferingId === item.version_id ? "Submitting..." : "Select Offering"}
                  </Button>
                </div>
              );
            })}
          </div>
        </section>
      )}

      {/* GST Invoices Table */}
      <section className="rounded-2xl border border-border bg-card p-5 space-y-4">
        <h2 className="text-base font-bold text-foreground flex items-center gap-2">
          <FileText className="h-4 w-4 text-primary" /> Commercial GST Invoices
        </h2>
        {(overview?.invoices ?? []).length === 0 ? (
          <p className="text-xs text-muted-foreground py-6 text-center">
            No GST invoices issued yet. Invoices appear automatically once a commercial subscription or add-on invoice is finalized.
          </p>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left text-xs">
              <thead className="border-b border-border text-muted-foreground">
                <tr>
                  <th className="py-2 pr-3">Invoice #</th>
                  <th className="py-2 px-3">FY &amp; Period</th>
                  <th className="py-2 px-3">Tax Breakdown</th>
                  <th className="py-2 px-3">Total</th>
                  <th className="py-2 px-3">Status</th>
                  <th className="py-2 pl-3 text-right">Document</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-border">
                {(overview?.invoices ?? []).map((inv) => (
                  <tr key={inv.id}>
                    <td className="py-3 pr-3 font-mono font-semibold text-foreground">{inv.invoice_number}</td>
                    <td className="py-3 px-3 text-muted-foreground">FY {inv.financial_year}</td>
                    <td className="py-3 px-3 tabular-nums text-muted-foreground">
                      {inv.igst_minor !== 0
                        ? `IGST ${formatMinorInr(inv.igst_minor, inv.currency)}`
                        : `CGST ${formatMinorInr(inv.cgst_minor, inv.currency)} + SGST ${formatMinorInr(inv.sgst_minor, inv.currency)}`}
                    </td>
                    <td className="py-3 px-3 font-semibold tabular-nums">{formatMinorInr(inv.total_minor, inv.currency)}</td>
                    <td className="py-3 px-3">
                      <span className="rounded-full bg-muted px-2.5 py-0.5 text-[10px] font-semibold uppercase">
                        {inv.status}
                      </span>
                    </td>
                    <td className="py-3 pl-3 text-right space-x-1.5">
                      {(inv.status === "open" || inv.status === "past_due") && inv.amount_due_minor > 0 && (
                        <Button
                          size="sm"
                          disabled={payingInvoiceId === inv.id}
                          className="h-7 bg-[#f97316] hover:bg-[#ea580c] text-white text-[11px]"
                          onClick={() => void handlePayInvoice(inv.id, inv.invoice_number)}
                        >
                          {payingInvoiceId === inv.id ? "Preparing..." : "Pay Now"}
                        </Button>
                      )}
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={downloadingId === inv.id}
                        className="h-7 text-[11px] gap-1"
                        onClick={() => void handleDownloadInvoice(inv.id)}
                      >
                        <Download className="h-3 w-3" />
                        {downloadingId === inv.id ? "Rendering..." : "Tax Invoice"}
                      </Button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </div>
  );
};
