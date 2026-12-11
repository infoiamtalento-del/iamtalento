# IAM Talento / TalentCIR — B2B Commercial Engine Deployment & Rollback Runbook

> **Target Supabase Project:** `uoxokxgbpylfsanffsxm`  
> **New Migrations Added (Additive & Non-Destructive):**
> 1. `supabase/migrations/20261208100000_phase0_security_and_billing_fixes.sql`
> 2. `supabase/migrations/20261208100100_phase1_multitenant_rbac.sql`
> 3. `supabase/migrations/20261208100200_phase2_commercial_catalog.sql`
> 4. `supabase/migrations/20261208100300_phase3_metering_and_quotas.sql`
> 5. `supabase/migrations/20261208100400_phase4_subscriptions_invoicing.sql`

---

## 1. Pre-Deployment Checklist (Required Before Any Live Schema Push)

- [ ] **Fresh Database Backup Verified:** Latest backup taken in `supabase/backups/uoxokxgbpylfsanffsxm_2026-12-03/` (73 tables, 404 rows, SHA-256 manifest verified). Take a fresh snapshot immediately before production apply.
- [ ] **Reconcile 10 Pending Local Migrations:** Live `uoxokxgbpylfsanffsxm` currently stops at `20261029101000_proctoring_30_layers` (+ ad-hoc `20261202122336_super_admin_zero_setup_access`). Test applying `20261029101100` through `20261126100000` followed by `20261208100000`–`20261208100400` on a **Supabase Branch / Staging clone** first!
- [ ] **Edge Function Secrets Confirmed:**
  - `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`, `RAZORPAY_WEBHOOK_SECRET`
  - `EMBED_WORKER_SECRET` (new P0 auth guard on `supabase/functions/embed-worker`)
  - Private storage bucket `invoices` created in Supabase Storage (non-public).
- [ ] **Super Admin Lockdown Email Approved (Decision D4):** Confirm the exact admin email(s) to seed into `public.platform_admins`.
- [ ] **Finance Sign-Off (Decisions D2 & D3):** Approve final INR prices and billable event definitions before publishing any `draft` product version in Pricing Studio.

---

## 2. Staged Production Rollout Sequence

### Step 1 — Apply Migrations to Staging Branch & Verify
```powershell
# Run automated PGlite backend + pricing + UI tests locally first
npx.cmd vitest run src/test/backend/commercial_engine.test.ts src/test/backend/security.test.ts src/test/backend/orgs.test.ts src/test/commercialPricing.test.ts
```

### Step 2 — Production Apply & Tenant Backfill Verification
1. Apply pending migrations (`20261029101100`–`20261126100000`) + Phase 0–4 migrations (`20261208100000`–`20261208100400`).
2. Verify both live employers (`Thesuper30`, `Super30 Tech`) were backfilled with valid `tenant_organizations` and `tenant_memberships` rows (`SELECT id, company_name, tenant_id FROM public.employers;`).
3. Verify all 21 live platform jobs remain valid under `chk_jobs_platform_or_owner`.

### Step 3 — Lock Down Super Admin Access (Closes `anon` Window Permanently)
Run via `service_role` in Supabase SQL Editor with your approved Super Admin email:
```sql
SELECT public.lock_super_admin_access('your-admin-email@domain.com');
```
Then verify:
- Unauthenticated `POST /rest/v1/rpc/admin_get_live_snapshot` returns `403 / Unauthorized`.
- Wrap `/super-admin` and `/admin/*` in `<RequireAuth role="admin" requireAal2>` once AAL2 TOTP MFA is enrolled for your admin user.

### Step 4 — Deploy Updated Edge Functions
```powershell
supabase functions deploy payments --no-verify-jwt
supabase functions deploy invoice-pdf
supabase functions deploy embed-worker
```

### Step 5 — Shadow Metering → Canary Enforcement → General Availability
1. **Shadow Mode (Default):** `platform_settings` starts with `commercial_enforcement_enabled = false` and `commercial_enforce_job_promotion = false`. Usage events are recorded idempotently without blocking legacy employer flows.
2. **Author & Publish Approved Catalog:** Open `/super-admin` → **Subscriptions & Plans** → **Commercial Control Plane & Pricing Studio**, configure final INR prices, simulate boundaries (`0`, `Quota`, `Quota + 1`, `Tier Edge`, `High Volume`), submit dual-control approval, and publish.
3. **Canary Enforcement:** Subscribe a test employer tenant (`create_commercial_subscription`), verify quota enforcement & GST invoice finalization end-to-end, then enable `commercial_enforcement_enabled = true` and `commercial_enforce_job_promotion = true` in `platform_settings`.

---

## 3. Reversible Rollback Plan

Because Phase 0–4 migrations are **100% additive** (no legacy columns or tables are dropped or overwritten):

### Emergency Enforcement Kill-Switch (< 5 seconds, Zero Downtime)
```sql
UPDATE public.platform_settings
SET value = 'false'::jsonb, updated_at = now()
WHERE key IN ('commercial_enforcement_enabled', 'commercial_enforce_job_promotion');
```
This immediately returns `check_quota()` and `promote_job()` to non-blocking shadow mode while preserving all captured audit & usage data.

### Full Schema Rollback (Only if Rolling Back Before Production Commercial Billing Starts)
```sql
BEGIN;
DROP TABLE IF EXISTS
  public.commercial_audit_events,
  public.usage_alert_rules,
  public.commercial_outbox_events,
  public.commercial_approvals,
  public.billing_adjustments,
  public.billing_webhook_inbox,
  public.commercial_invoice_payments,
  public.commercial_invoice_lines,
  public.commercial_invoices,
  public.invoice_sequences,
  public.usage_credit_ledger,
  public.usage_credit_accounts,
  public.usage_quota_reservations,
  public.usage_period_aggregates,
  public.tenant_usage_events,
  public.tenant_feature_overrides,
  public.commercial_subscription_items,
  public.commercial_subscriptions,
  public.tenant_pricing_overrides,
  public.tenant_pricing_contracts,
  public.pricing_tiers,
  public.pricing_rate_cards,
  public.pricing_product_versions,
  public.pricing_products,
  public.commercial_features,
  public.usage_meters,
  public.support_preview_sessions,
  public.membership_role_assignments,
  public.tenant_role_permission_grants,
  public.tenant_roles,
  public.platform_role_permissions,
  public.platform_staff_roles
CASCADE;
COMMIT;
```
Legacy tables (`employer_subscriptions`, `payment_orders`, `wallet_accounts`, `wallet_ledger_entries`, `platform_services`, `service_purchases`, `talent_packages`, `coupons`) remain completely intact throughout.
