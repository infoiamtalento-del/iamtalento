// Commercial GST Invoice Renderer & Private Signed-URL Issuer
// Reads immutable finalized commercial_invoices + commercial_invoice_lines,
// verifies caller authorization (tenant billing.view or platform finance),
// stores an archived invoice artifact in private bucket `invoices`, and returns a signed URL.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";
import { getCorsHeaders, handleCors } from "../_shared/cors.ts";

const json = (body: unknown, status = 200, req?: Request) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...getCorsHeaders(req), "Content-Type": "application/json" },
  });

const fmtMoney = (minor: number, currency = "INR") => {
  const cur = String(currency || "INR").trim().toUpperCase();
  const locale = cur === "INR" ? "en-IN" : "en-US";
  return `${cur} ${(Number(minor || 0) / 100).toLocaleString(locale, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
};

function escapeHtml(s: unknown): string {
  return String(s ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function renderInvoiceHtml(inv: Record<string, any>, lines: Array<Record<string, any>>): string {
  const seller = (inv.seller_snapshot ?? {}) as Record<string, unknown>;
  const buyer = (inv.buyer_snapshot ?? {}) as Record<string, unknown>;
  const cur = String(inv.currency || "INR").trim().toUpperCase();
  const isCreditNote = Boolean(inv.credit_note_for_invoice_id);
  const docTitle = isCreditNote ? "CREDIT NOTE" : "TAX INVOICE";
  const rows = lines
    .map(
      (l, i) => `
      <tr>
        <td style="padding:8px;border-bottom:1px solid #e5e7eb;">${i + 1}</td>
        <td style="padding:8px;border-bottom:1px solid #e5e7eb;">${escapeHtml(l.description)}<div style="font-size:11px;color:#64748b;">${escapeHtml(l.product_name_snapshot)}</div></td>
        <td style="padding:8px;border-bottom:1px solid #e5e7eb;text-align:right;">${escapeHtml(l.quantity)} ${escapeHtml(l.unit_key ?? "")}</td>
        <td style="padding:8px;border-bottom:1px solid #e5e7eb;text-align:right;">${fmtMoney(l.unit_amount_minor, cur)}</td>
        <td style="padding:8px;border-bottom:1px solid #e5e7eb;text-align:right;font-weight:600;">${fmtMoney(l.total_minor, cur)}</td>
      </tr>`
    )
    .join("");

  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>${docTitle} ${escapeHtml(inv.invoice_number)}</title></head>
<body style="font-family:Inter,Arial,sans-serif;color:#0f172a;max-width:820px;margin:32px auto;padding:24px;border:1px solid #e2e8f0;border-radius:12px;">
  <div style="display:flex;justify-content:space-between;align-items:flex-start;border-bottom:2px solid #0f1b3d;padding-bottom:16px;">
    <div>
      <div style="font-size:20px;font-weight:700;color:#0f1b3d;">${escapeHtml(seller.legal_name ?? "IAM Talento / TalentCIR")}</div>
      <div style="font-size:12px;color:#475569;">State: ${escapeHtml(seller.state ?? "Karnataka")} · SAC: ${escapeHtml(seller.sac_code ?? "998314")}</div>
    </div>
    <div style="text-align:right;">
      <div style="font-size:18px;font-weight:700;color:#f97316;">${docTitle}</div>
      <div style="font-size:13px;font-weight:600;">${escapeHtml(inv.invoice_number)}</div>
      <div style="font-size:12px;color:#64748b;">FY ${escapeHtml(inv.financial_year)} · Status: ${escapeHtml(String(inv.status).toUpperCase())}</div>
    </div>
  </div>
  <div style="display:flex;justify-content:space-between;margin:20px 0;font-size:13px;">
    <div>
      <div style="font-weight:700;color:#0f1b3d;margin-bottom:4px;">Billed To</div>
      <div>${escapeHtml(buyer.company_name ?? "Organization")}</div>
      <div>GSTIN: ${escapeHtml(inv.buyer_gstin ?? "Unregistered")}</div>
      <div>Place of Supply: ${escapeHtml(inv.buyer_state ?? "India")}</div>
    </div>
    <div style="text-align:right;">
      <div>Issued: ${escapeHtml(inv.finalized_at ? String(inv.finalized_at).slice(0, 10) : String(inv.created_at).slice(0, 10))}</div>
      ${inv.due_at ? `<div>Due Date: ${escapeHtml(String(inv.due_at).slice(0, 10))}</div>` : ""}
    </div>
  </div>
  <table style="width:100%;border-collapse:collapse;font-size:13px;margin-top:12px;">
    <thead>
      <tr style="background:#0f1b3d;color:#ffffff;">
        <th style="padding:8px;text-align:left;">#</th>
        <th style="padding:8px;text-align:left;">Description</th>
        <th style="padding:8px;text-align:right;">Qty</th>
        <th style="padding:8px;text-align:right;">Unit Price</th>
        <th style="padding:8px;text-align:right;">Amount</th>
      </tr>
    </thead>
    <tbody>${rows}</tbody>
  </table>
  <div style="margin-top:20px;margin-left:auto;max-width:320px;font-size:13px;">
    <div style="display:flex;justify-content:space-between;padding:4px 0;"><span>Subtotal</span><span>${fmtMoney(inv.subtotal_minor, cur)}</span></div>
    ${Number(inv.discount_minor) !== 0 ? `<div style="display:flex;justify-content:space-between;padding:4px 0;"><span>Discount</span><span>-${fmtMoney(inv.discount_minor, cur)}</span></div>` : ""}
    <div style="display:flex;justify-content:space-between;padding:4px 0;"><span>Taxable Value</span><span>${fmtMoney(inv.taxable_minor, cur)}</span></div>
    ${Number(inv.cgst_minor) !== 0 ? `<div style="display:flex;justify-content:space-between;padding:4px 0;"><span>CGST (${Number(inv.gst_rate) / 2}%)</span><span>${fmtMoney(inv.cgst_minor, cur)}</span></div>` : ""}
    ${Number(inv.sgst_minor) !== 0 ? `<div style="display:flex;justify-content:space-between;padding:4px 0;"><span>SGST (${Number(inv.gst_rate) / 2}%)</span><span>${fmtMoney(inv.sgst_minor, cur)}</span></div>` : ""}
    ${Number(inv.igst_minor) !== 0 ? `<div style="display:flex;justify-content:space-between;padding:4px 0;"><span>IGST (${inv.gst_rate}%)</span><span>${fmtMoney(inv.igst_minor, cur)}</span></div>` : ""}
    <div style="display:flex;justify-content:space-between;padding:8px 0;border-top:2px solid #0f1b3d;font-weight:700;font-size:15px;"><span>Total</span><span>${fmtMoney(inv.total_minor, cur)}</span></div>
  </div>
</body></html>`;
}

Deno.serve(async (req) => {
  const corsResponse = handleCors(req);
  if (corsResponse) return corsResponse;

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const authHeader = req.headers.get("Authorization") ?? "";
  const userClient = createClient(supabaseUrl, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: authHeader } },
  });
  const admin = createClient(supabaseUrl, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

  try {
    const { data: userData } = await userClient.auth.getUser();
    if (!userData?.user) return json({ error: "Unauthorized" }, 401, req);

    const body = await req.json().catch(() => ({}));
    const invoiceId = body.invoiceId as string | undefined;
    if (!invoiceId) return json({ error: "invoiceId is required" }, 400, req);

    // RLS on userClient enforces tenant billing.view OR platform.tenant.commercial.read
    const { data: inv, error: invErr } = await userClient
      .from("commercial_invoices")
      .select("*")
      .eq("id", invoiceId)
      .single();
    if (invErr || !inv) return json({ error: "Invoice not found or access denied" }, 404, req);

    const { data: lines } = await userClient
      .from("commercial_invoice_lines")
      .select("*")
      .eq("invoice_id", invoiceId)
      .order("created_at", { ascending: true });

    const html = renderInvoiceHtml(inv, lines ?? []);
    const safeNumber = String(inv.invoice_number).replace(/[^A-Za-z0-9_-]/g, "_");
    const safeFy = String(inv.financial_year).replace(/[^A-Za-z0-9_-]/g, "_");
    const storagePath = `${inv.tenant_id}/${safeFy}/${safeNumber}.html`;

    const { error: uploadErr } = await admin.storage
      .from("invoices")
      .upload(storagePath, new TextEncoder().encode(html), {
        contentType: "text/html; charset=utf-8",
        upsert: true,
      });

    if (!uploadErr) {
      await admin.from("commercial_invoices").update({ pdf_path: storagePath }).eq("id", invoiceId);
      const { data: signed } = await admin.storage.from("invoices").createSignedUrl(storagePath, 300);
      return json({ invoiceNumber: inv.invoice_number, path: storagePath, signedUrl: signed?.signedUrl ?? null, html }, 200, req);
    }

    // Fallback: return rendered HTML directly if private `invoices` bucket is not provisioned yet
    return json({ invoiceNumber: inv.invoice_number, path: null, signedUrl: null, html }, 200, req);
  } catch (e) {
    return json({ error: (e as Error).message }, 500, req);
  }
});
