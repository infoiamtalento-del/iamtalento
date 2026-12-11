// @vitest-environment node
import { beforeAll, describe, expect, it } from "vitest";
import { createDb, uuid, type Db } from "./harness";

const ADMIN_A = uuid(901);
const ADMIN_B = uuid(902);
const OWNER_1 = uuid(903);
const INVITED_ADMIN_1 = uuid(904);
const OWNER_2 = uuid(905);
const RECRUITER_1 = uuid(906);
const CAND_1 = uuid(907);

let db: Db;
let tenant1: string;
let tenant2: string;

beforeAll(async () => {
  db = await createDb();

  await db.signUp(ADMIN_A, "admin_a@talento.dev", { full_name: "Admin Alice" });
  await db.signUp(ADMIN_B, "admin_b@talento.dev", { full_name: "Admin Bob" });
  await db.signUp(OWNER_1, "owner1@acme.dev", { full_name: "Acme Owner", role: "employer", company_name: "Acme Corp" });
  await db.signUp(OWNER_2, "owner2@globex.dev", { full_name: "Globex Owner", role: "employer", company_name: "Globex Inc" });
  await db.signUp(INVITED_ADMIN_1, "invited_admin@acme.dev", { full_name: "Invited Admin", role: "employer", company_name: "Temp Co" });
  await db.signUp(RECRUITER_1, "recruiter@acme.dev", { full_name: "Recruiter Riya", role: "employer", company_name: "Recruiter Co" });
  await db.signUp(CAND_1, "cand1@test.dev", { full_name: "Candidate One", role: "employee" });

  await db.admin();
  await db.q(`insert into public.platform_admins (user_id) values ($1), ($2)`, [ADMIN_A, ADMIN_B]);
  await db.q(`update public.employers set verification_status = 'verified'`);

  const emps = await db.q<{ user_id: string; tenant_id: string }>(`select user_id, tenant_id from public.employers`);
  tenant1 = emps.find((e) => e.user_id === OWNER_1)!.tenant_id;
  tenant2 = emps.find((e) => e.user_id === OWNER_2)!.tenant_id;

  // Set tenant1 billing state to Karnataka (intra-state CGST+SGST) and tenant2 to Maharashtra (inter-state IGST)
  await db.q(`update public.tenant_organizations set billing_state = 'Karnataka', gstin = '29ABCDE1234F1Z5' where id = $1`, [tenant1]);
  await db.q(`update public.tenant_organizations set billing_state = 'Maharashtra', gstin = '27ABCDE1234F1Z5' where id = $1`, [tenant2]);

  // Add INVITED_ADMIN_1 as admin of tenant1 (multi-tenant membership) and RECRUITER_1 as recruiter of tenant1
  await db.q(
    `insert into public.tenant_memberships (tenant_id, user_id, role, status) values ($1, $2, 'admin', 'active'), ($1, $3, 'recruiter', 'active') on conflict (tenant_id, user_id) do nothing`,
    [tenant1, INVITED_ADMIN_1, RECRUITER_1]
  );

  // Give OWNER_1 a complete employer profile so jobs can be published
  await db.user(OWNER_1);
  await db.q(`select public.save_employer_profile($1::jsonb)`, [
    JSON.stringify({
      company_name: "Acme Corp",
      industry: "Software & SaaS",
      num_employees: "51-200",
      hq_city: "Bengaluru",
      official_email: "billing@acme.dev",
      description: "Enterprise engineering and hiring intelligence organization.",
    }),
  ]);
}, 120_000);

describe("Phase 0: P0 Security & Billing Fixes", () => {
  it("custom_access_token_hook resolves the exact caller (no variable-shadowing tautology)", async () => {
    await db.admin();
    const [{ hook: candClaims }] = await db.q<{ hook: any }>(
      `select public.custom_access_token_hook($1::jsonb) as hook`,
      [JSON.stringify({ user_id: CAND_1, claims: {} })]
    );
    expect(candClaims.claims.app_role).toBe("employee");
    expect(candClaims.claims.is_admin).toBe(false);

    const [{ hook: adminClaims }] = await db.q<{ hook: any }>(
      `select public.custom_access_token_hook($1::jsonb) as hook`,
      [JSON.stringify({ user_id: ADMIN_A, claims: {} })]
    );
    expect(adminClaims.claims.is_admin).toBe(true);

    const [{ hook: ownerClaims }] = await db.q<{ hook: any }>(
      `select public.custom_access_token_hook($1::jsonb) as hook`,
      [JSON.stringify({ user_id: OWNER_1, claims: {} })]
    );
    expect(ownerClaims.claims.tenant_id).toBe(tenant1);
    expect(ownerClaims.claims.tenant_role).toBe("owner");
  });

  it("populates tenant_id on employer wallet_topup and routes refunds back to tenant wallet", async () => {
    await db.user(OWNER_1);
    const [order] = await db.q<any>(
      `select * from public.create_payment_order('wallet_topup', null, null, 'Karnataka', null, 'p0-emp-topup-1', 'razorpay', 5000)`
    );
    expect(order.tenant_id).toBe(tenant1);

    await db.admin();
    await db.q(`select public.fulfill_payment_order($1, 'pay_rzp_p0_1')`, [order.id]);

    const [tw] = await db.q<{ balance: string }>(
      `select balance from public.wallet_accounts where owner_type = 'tenant' and tenant_id = $1`,
      [tenant1]
    );
    expect(Number(tw.balance)).toBe(5000);

    // Purchase employer add-on service -> debits TENANT wallet (not candidate wallet)
    await db.user(OWNER_1);
    const [svc] = await db.q<any>(`select * from public.purchase_service('job_spotlight')`);
    expect(svc.tenant_id).toBe(tenant1);

    await db.admin();
    const [twAfterSvc] = await db.q<{ balance: string }>(
      `select balance from public.wallet_accounts where owner_type = 'tenant' and tenant_id = $1`,
      [tenant1]
    );
    expect(Number(twAfterSvc.balance)).toBe(4001);

    // Admin refund on employer order credits TENANT wallet (not candidate wallet)
    await db.user(ADMIN_A);
    await db.q(`select public.admin_refund_payment_order($1, 'Duplicate topup refund test')`, [order.id]);
    await db.admin();
    const [twAfterRefund] = await db.q<{ balance: string }>(
      `select balance from public.wallet_accounts where owner_type = 'tenant' and tenant_id = $1`,
      [tenant1]
    );
    expect(Number(twAfterRefund.balance)).toBe(9001);
  });
});

describe("Phase 1: Multi-Tenant Identity & Scoped Multi-Role RBAC", () => {
  it("returns multiple memberships in get_my_context and enforces active membership in resolve_active_tenant", async () => {
    await db.user(INVITED_ADMIN_1);
    const [{ ctx }] = await db.q<{ ctx: any }>(`select public.get_my_context() as ctx`);
    expect(Array.isArray(ctx.memberships)).toBe(true);
    expect(ctx.memberships.length).toBeGreaterThanOrEqual(2);

    // Allowed for tenant1 (member), denied for tenant2 (non-member -> spoofing rejected)
    const [{ resolved }] = await db.q<{ resolved: string }>(
      `select public.resolve_active_tenant($1, 'billing.view') as resolved`,
      [tenant1]
    );
    expect(resolved).toBe(tenant1);

    const err = await db.fails(`select public.resolve_active_tenant($1, 'billing.view')`, [tenant2]);
    expect(err).toMatch(/Unauthorized/i);
  });

  it("supports scoped secondary role assignment with expiry, blocks privilege escalation & cross-tenant job scope", async () => {
    await db.user(OWNER_1);
    const [{ create_job: scopedJob }] = await db.q<any>(
      `select public.create_job($1::jsonb)`,
      [JSON.stringify({ designation: "Scoped Role Test Role", job_description: "Testing job-scoped RBAC boundaries cleanly.", work_mode: "Remote", job_type: "Full-time", skills: ["TypeScript"] })]
    );

    // Non-owner admin cannot escalate themselves to 'owner'
    await db.user(INVITED_ADMIN_1);
    const escErr = await db.fails(
      `select public.assign_member_scoped_role($1, $2, 'owner', 'tenant', null, null)`,
      [tenant1, INVITED_ADMIN_1]
    );
    expect(escErr).toMatch(/Unauthorized|owner/i);

    // Owner cannot inject a fake or cross-tenant job UUID as job scope
    await db.user(OWNER_1);
    const badScopeErr = await db.fails(
      `select public.assign_member_scoped_role($1, $2, 'hiring_manager', 'job', $3, now() + interval '1 hour')`,
      [tenant1, RECRUITER_1, uuid(777)]
    );
    expect(badScopeErr).toMatch(/Invalid job scope/i);

    await db.q(
      `select public.assign_member_scoped_role($1, $2, 'billing_admin', 'tenant', null, now() + interval '1 hour')`,
      [tenant1, RECRUITER_1]
    );

    // Recruiter normally lacks billing.manage, now granted via active scoped billing_admin role
    await db.user(RECRUITER_1);
    const [{ allowed }] = await db.q<{ allowed: boolean }>(
      `select public.has_tenant_permission($1, 'billing.manage') as allowed`,
      [tenant1]
    );
    expect(allowed).toBe(true);

    // Job-scoped role on real tenant1 job expires -> denied
    await db.user(OWNER_1);
    await db.q(
      `select public.assign_member_scoped_role($1, $2, 'hiring_manager', 'job', $3, now() - interval '1 minute')`,
      [tenant1, RECRUITER_1, scopedJob.id]
    );
    await db.user(RECRUITER_1);
    const [{ expired_allowed }] = await db.q<{ expired_allowed: boolean }>(
      `select public.has_tenant_scoped_permission($1, 'interview.feedback', 'job', $2) as expired_allowed`,
      [tenant1, scopedJob.id]
    );
    expect(expired_allowed).toBe(false);
  });

  it("enforces ticket + AAL2 on delegated support sessions while allowing audited read-only preview", async () => {
    await db.user(ADMIN_A, { aal: "aal1" });
    const [preview] = await db.q<any>(
      `select * from public.start_support_preview_session('user_preview', $1, $2, 'Investigating quota display')`,
      [OWNER_1, tenant1]
    );
    expect(preview.read_only).toBe(true);

    const aalErr = await db.fails(
      `select * from public.start_support_preview_session('support_session', $1, $2, 'Reproducing checkout error', 'SUP-401')`,
      [OWNER_1, tenant1]
    );
    expect(aalErr).toMatch(/AAL2/i);
  });
});

describe("Phase 2: Versioned Catalog, Immutability, Dual Approvals & 8-Model Pricing Simulator", () => {
  let prodId: string;
  let ver1Id: string;
  let ver2Id: string;
  let rateCardGradId: string;

  it("authors draft version with flat + per_seat + tiered_graduated + package + cost_plus, validates tiers, simulates & publishes with dual-person approval", async () => {
    await db.user(ADMIN_A);
    const [prod] = await db.q<any>(
      `select * from public.admin_create_pricing_product('test_growth_pro', 'plan', 'Growth Pro Test', 'employer', 'Test commercial plan', true)`
    );
    prodId = prod.id;

    const [v1] = await db.q<any>(
      `select * from public.admin_create_product_version($1, 'INR', 'month', 1, 'Initial v1 release')`,
      [prodId]
    );
    ver1Id = v1.id;

    // Base flat fee: ₹10,000/mo (1,000,000 paise)
    await db.q(`select public.admin_upsert_rate_card($1::jsonb)`, [
      JSON.stringify({
        product_version_id: ver1Id,
        line_item_key: "base_fee",
        invoice_label: "Growth Pro Base Subscription",
        pricing_model: "flat",
        price_amount_minor: 1000000,
        limit_policy: "unlimited",
        sort_order: 1,
      }),
    ]);

    // Seats: 2 included, ₹1,000 (100,000 paise) per extra seat
    await db.q(`select public.admin_upsert_rate_card($1::jsonb)`, [
      JSON.stringify({
        product_version_id: ver1Id,
        feature_key: "tenant.member_seats",
        line_item_key: "seats",
        invoice_label: "Additional Recruiter Seats",
        pricing_model: "per_seat",
        price_amount_minor: 100000,
        unit_key: "seat",
        included_quantity: 2,
        limit_policy: "bill_overage",
        sort_order: 2,
      }),
    ]);

    // Active jobs: 2 included, hard_stop at 2
    await db.q(`select public.admin_upsert_rate_card($1::jsonb)`, [
      JSON.stringify({
        product_version_id: ver1Id,
        feature_key: "recruitment.active_jobs",
        line_item_key: "active_jobs",
        invoice_label: "Active Job Postings",
        pricing_model: "per_unit",
        price_amount_minor: 0,
        unit_key: "job_slot",
        included_quantity: 2,
        hard_limit_quantity: 2,
        limit_policy: "hard_stop",
        sort_order: 3,
      }),
    ]);

    // CIR Unlocks: 5 included, tiered_graduated overage (0-10 @ ₹200, 10+ @ ₹150)
    const [rcGrad] = await db.q<any>(`select * from public.admin_upsert_rate_card($1::jsonb)`, [
      JSON.stringify({
        product_version_id: ver1Id,
        feature_key: "cir.report_unlocks",
        line_item_key: "cir_unlocks",
        invoice_label: "CIR Report Unlocks",
        pricing_model: "tiered_graduated",
        price_amount_minor: 0,
        unit_key: "unlock",
        included_quantity: 5,
        limit_policy: "bill_overage",
        overage_enabled: true,
        sort_order: 4,
      }),
    ]);
    rateCardGradId = rcGrad.id;

    // Tier gap rejection test
    const gapErr = await db.fails(`select public.admin_replace_pricing_tiers($1, $2::jsonb)`, [
      rateCardGradId,
      JSON.stringify([
        { unit_from: 0, unit_to: 10, unit_amount_minor: 20000 },
        { unit_from: 12, unit_to: null, unit_amount_minor: 15000 },
      ]),
    ]);
    expect(gapErr).toMatch(/Tier gap or overlap/i);

    // Valid contiguous tiers
    await db.q(`select public.admin_replace_pricing_tiers($1, $2::jsonb)`, [
      rateCardGradId,
      JSON.stringify([
        { unit_from: 0, unit_to: 10, unit_amount_minor: 20000 },
        { unit_from: 10, unit_to: null, unit_amount_minor: 15000 },
      ]),
    ]);

    // AI Interviews: cost_plus 20% markup (2000 bps)
    await db.q(`select public.admin_upsert_rate_card($1::jsonb)`, [
      JSON.stringify({
        product_version_id: ver1Id,
        feature_key: "ai.interview_minutes",
        line_item_key: "ai_minutes",
        invoice_label: "AI Interview Compute (Cost + 20%)",
        pricing_model: "cost_plus",
        price_amount_minor: 0,
        markup_basis_points: 2000,
        unit_key: "minute",
        included_quantity: 0,
        limit_policy: "bill_overage",
        sort_order: 5,
      }),
    ]);

    // Validate version
    const [{ val }] = await db.q<{ val: any }>(`select public.admin_validate_product_version($1) as val`, [ver1Id]);
    expect(val.valid).toBe(true);

    // Simulate boundary: 4 seats (2 extra = ₹2,000), 20 CIR unlocks (5 incl, 10 @ ₹200 = ₹2,000, 5 @ ₹150 = ₹750), ₹500 AI cost (+20% = ₹600)
    // Subtotal = ₹10,000 + ₹2,000 + ₹2,750 + ₹600 = ₹15,350 (1,535,000 paise); Karnataka 18% GST = ₹2,763 (276,300 -> CGST 138,150 + SGST 138,150)
    const [{ sim }] = await db.q<{ sim: any }>(
      `select public.admin_simulate_product_version($1, $2::jsonb, 4, 'Karnataka', 0, $3::jsonb) as sim`,
      [ver1Id, JSON.stringify({ "cir.report_unlocks": 20 }), JSON.stringify({ "ai.interview_minutes": 50000 })]
    );
    expect(sim.subtotal_minor).toBe(1535000);
    expect(sim.tax_minor).toBe(276300);
    expect(sim.cgst_minor).toBe(138150);
    expect(sim.sgst_minor).toBe(138150);
    expect(sim.igst_minor).toBe(0);
    expect(sim.total_minor).toBe(1811300);

    // Dual-person approval: ADMIN_A requests, ADMIN_A cannot self-approve, ADMIN_B approves
    const [appr] = await db.q<any>(
      `select * from public.admin_request_commercial_approval('price_publish', 'pricing_product_versions', $1, 'Launch v1', '{}'::jsonb, null, 'appr-v1')`,
      [ver1Id]
    );
    const selfErr = await db.fails(`select * from public.admin_decide_commercial_approval($1, true, 'self')`, [appr.id]);
    expect(selfErr).toMatch(/Dual-control violation/i);

    await db.user(ADMIN_B);
    const [approved] = await db.q<any>(`select * from public.admin_decide_commercial_approval($1, true, 'Finance signed off')`, [appr.id]);
    expect(approved.status).toBe("approved");

    const [published] = await db.q<any>(`select * from public.admin_publish_product_version($1, $2)`, [ver1Id, appr.id]);
    expect(published.status).toBe("published");
  });

  it("blocks mutation of published product versions, rate cards, and tiers via DB triggers, and grandfathers active subscriptions when v2 publishes", async () => {
    await db.admin();
    const mutVerErr = await db.fails(`update public.pricing_product_versions set currency = 'USD' where id = $1`, [ver1Id]);
    expect(mutVerErr).toMatch(/immutable/i);

    const mutRcErr = await db.fails(`update public.pricing_rate_cards set price_amount_minor = 9999999 where id = $1`, [rateCardGradId]);
    expect(mutRcErr).toMatch(/immutable/i);

    const mutTierErr = await db.fails(`update public.pricing_tiers set unit_amount_minor = 99999 where rate_card_id = $1`, [rateCardGradId]);
    expect(mutTierErr).toMatch(/immutable/i);

    // Subscribe tenant1 to v1
    await db.user(ADMIN_A);
    const [sub] = await db.q<any>(
      `select * from public.create_commercial_subscription($1, $2, null, 0, 'internal', 'active')`,
      [tenant1, ver1Id]
    );
    expect(sub.plan_product_version_id).toBe(ver1Id);

    // Publish v2 with doubled base price (₹20,000) -> tenant1 remains pinned to v1!
    const [v2] = await db.q<any>(
      `select * from public.admin_create_product_version($1, 'INR', 'month', 1, 'v2 price increase')`,
      [prodId]
    );
    ver2Id = v2.id;
    await db.q(`select public.admin_upsert_rate_card($1::jsonb)`, [
      JSON.stringify({
        product_version_id: ver2Id,
        line_item_key: "base_fee",
        invoice_label: "Growth Pro v2 Base",
        pricing_model: "flat",
        price_amount_minor: 2000000,
      }),
    ]);
    await db.q(`select * from public.admin_publish_product_version($1)`, [ver2Id]);

    const [subCheck] = await db.q<any>(`select plan_product_version_id from public.commercial_subscriptions where id = $1`, [sub.id]);
    expect(subCheck.plan_product_version_id).toBe(ver1Id);
  });
});

describe("Phase 3: Usage Metering, Idempotency, Atomic Quotas & Prepaid Credit Ledger", () => {
  it("deduplicates replayed usage events so double-counting never occurs", async () => {
    await db.user(OWNER_1);
    const [{ r1 }] = await db.q<{ r1: any }>(
      `select public.record_usage_event($1, 'cir.report_unlocks', 3, 'idem-cir-1', 'cir-service', 'candidate', $2) as r1`,
      [tenant1, CAND_1]
    );
    expect(r1.duplicate).toBe(false);
    expect(Number(r1.used_quantity)).toBe(3);

    // Replay exact same idempotency_key
    const [{ r2 }] = await db.q<{ r2: any }>(
      `select public.record_usage_event($1, 'cir.report_unlocks', 3, 'idem-cir-1', 'cir-service', 'candidate', $2) as r2`,
      [tenant1, CAND_1]
    );
    expect(r2.duplicate).toBe(true);

    // Ensure aggregate stayed at 3 (not 6)
    const [{ ent }] = await db.q<{ ent: any }>(`select public.resolve_tenant_entitlement($1, 'cir.report_unlocks') as ent`, [tenant1]);
    expect(Number(ent.used_quantity)).toBe(3);
  });

  it("enforces hard-stop limits atomically, releases failed reservations, and protects prepaid credit ledger immutability", async () => {
    // Active jobs on tenant1 has hard_limit = 2 (hard_stop)
    await db.user(OWNER_1);
    const [res1] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'job-res-1', 'job', 'j1', 600)`,
      [tenant1]
    );
    const [res2] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'job-res-2', 'job', 'j2', 600)`,
      [tenant1]
    );
    expect(res1.status).toBe("reserved");
    expect(res2.status).toBe("reserved");

    // 3rd reservation exceeds hard_limit=2 -> denied with P0402
    const overErr = await db.fails(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'job-res-3', 'job', 'j3', 600)`,
      [tenant1]
    );
    expect(overErr).toMatch(/Plan hard limit reached/i);

    // Release res2 (simulating failed downstream job) -> slot freed -> res3 now succeeds!
    await db.q(`select public.release_tenant_quota($1, 'job publish rolled back')`, [res2.id]);
    const [res3] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'job-res-3', 'job', 'j3', 600)`,
      [tenant1]
    );
    await db.q(`select public.commit_tenant_quota($1, 1, 'evt-job-res-3')`, [res3.id]);

    // Prepaid credit grant + consume + immutability check on tenant2 (no subscription, prepaid credits only)
    await db.user(ADMIN_A);
    const [{ grant }] = await db.q<{ grant: any }>(
      `select public.admin_grant_usage_credits($1, 'candidate.verified_profile_unlocks', 1, 'Welcome 1 verified unlock', 'promo', null, now() + interval '30 days', 'grant-t2-1') as grant`,
      [tenant2]
    );
    expect(Number(grant.balance)).toBe(1);

    // Reserve the 1 credit, second concurrent attempt fails cleanly
    await db.user(OWNER_2);
    const [cr1] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'candidate.verified_profile_unlocks', 1, 't2-cr-1', 'candidate', $2, 600)`,
      [tenant2, CAND_1]
    );
    const cr2Err = await db.fails(
      `select * from public.reserve_tenant_quota($1, 'candidate.verified_profile_unlocks', 1, 't2-cr-2', 'candidate', $2, 600)`,
      [tenant2, CAND_1]
    );
    expect(cr2Err).toMatch(/Insufficient prepaid usage credits/i);

    await db.q(`select public.commit_tenant_quota($1, 1, 'evt-t2-cr-1')`, [cr1.id]);

    // Attempt direct tampering on usage_credit_ledger & tenant_usage_events -> blocked by triggers!
    await db.admin();
    expect(await db.fails(`delete from public.usage_credit_ledger`)).toMatch(/immutable/i);
    expect(await db.fails(`update public.tenant_usage_events set quantity = 0`)).toMatch(/immutable/i);
  });

  it("enforces promote_job() when commercial_enforce_job_promotion flag is enabled", async () => {
    await db.user(OWNER_1);
    const [{ create_job: job }] = await db.q<any>(
      `select public.create_job($1::jsonb)`,
      [JSON.stringify({ designation: "Backend Staff Engineer", job_description: "Build scalable Postgres multi-tenant billing services.", work_mode: "Remote", job_type: "Full-time", skills: ["PostgreSQL"] })]
    );

    // Enable enforcement flag
    await db.admin();
    await db.q(`update public.platform_settings set value = 'true'::jsonb where key = 'commercial_enforce_job_promotion'`);

    // Without spotlight credits or plan rate card -> promote_job fails with entitlement/quota denial
    await db.user(OWNER_1);
    const denied = await db.fails(`select public.promote_job($1, 'sponsored', 7)`, [job.id]);
    expect(denied).toMatch(/Entitlement denied|credits|limit/i);

    // Grant 10 spotlight days -> promote_job succeeds and consumes 7 days!
    await db.user(ADMIN_A);
    await db.q(
      `select public.admin_grant_usage_credits($1, 'recruitment.job_spotlight_days', 10, 'Spotlight pack', 'purchase', null, now() + interval '60 days', 'grant-spot-1')`,
      [tenant1]
    );
    await db.user(OWNER_1);
    const [{ promote_job: promoted }] = await db.q<any>(`select public.promote_job($1, 'sponsored', 7)`, [job.id]);
    expect(promoted.is_sponsored).toBe(true);
  });
});

describe("Phase 4: Indian GST Invoicing, Gapless FY Sequences, Webhooks & Cross-Tenant Isolation", () => {
  let invoiceId: string;

  it("generates invoice preview, mints gapless FY invoice numbers, enforces finalized immutability, issues credit notes, and dedupes webhooks", async () => {
    await db.user(ADMIN_A);
    const [draft] = await db.q<any>(`select * from public.generate_commercial_invoice_preview($1)`, [tenant1]);
    expect(draft.status).toBe("draft");
    expect(Number(draft.cgst_minor)).toBeGreaterThan(0);
    expect(Number(draft.sgst_minor)).toBeGreaterThan(0);
    expect(Number(draft.igst_minor)).toBe(0);

    const [fin] = await db.q<any>(`select * from public.finalize_commercial_invoice($1, 15)`, [draft.id]);
    invoiceId = fin.id;
    expect(fin.status).toBe("open");
    expect(fin.invoice_number).toMatch(/^TCIR\/\d{2}-\d{2}\/000001$/);

    // Finalized invoice and its lines are immutable
    await db.admin();
    expect(await db.fails(`update public.commercial_invoices set total_minor = 0 where id = $1`, [invoiceId])).toMatch(/immutable/i);
    expect(await db.fails(`delete from public.commercial_invoice_lines where invoice_id = $1`, [invoiceId])).toMatch(/immutable/i);

    // Create checkout order linked to invoice & reconcile payment -> invoice becomes PAID
    await db.user(OWNER_1);
    const [chkOrder] = await db.q<any>(`select * from public.create_commercial_checkout_order($1, 'razorpay', 'chk-1')`, [invoiceId]);
    expect(chkOrder.tenant_id).toBe(tenant1);

    await db.admin();
    await db.q(`select public.fulfill_payment_order($1, 'pay_rzp_inv_1')`, [chkOrder.id]);
    const [paidInv] = await db.q<any>(`select * from public.apply_payment_order_to_invoice($1, $2)`, [invoiceId, chkOrder.id]);
    expect(paidInv.status).toBe("paid");
    expect(Number(paidInv.amount_due_minor)).toBe(0);

    // Issue partial credit note without mutating original invoice lines
    await db.user(ADMIN_A);
    const [{ cn }] = await db.q<{ cn: any }>(
      `select public.issue_commercial_credit_note($1, 100000, 'Goodwill SLA credit') as cn`,
      [invoiceId]
    );
    expect(cn.credit_note.invoice_number).toMatch(/^TCIR-CN\/\d{2}-\d{2}\/000001$/);

    // Durable webhook inbox dedupe
    await db.admin();
    const [{ wh1 }] = await db.q<{ wh1: any }>(
      `select public.ingest_billing_webhook('razorpay', 'evt_rzp_dup_1', 'payment.captured', '{"ok":true}'::jsonb, true) as wh1`
    );
    const [{ wh2 }] = await db.q<{ wh2: any }>(
      `select public.ingest_billing_webhook('razorpay', 'evt_rzp_dup_1', 'payment.captured', '{"ok":true}'::jsonb, true) as wh2`
    );
    expect(wh1.duplicate).toBe(false);
    expect(wh2.duplicate).toBe(true);
  });

  it("blocks cross-tenant access on all commercial tables and composite FK spoofing", async () => {
    // Tenant2 owner cannot read tenant1 invoices, usage events, or subscriptions
    await db.user(OWNER_2);
    expect((await db.q(`select count(*)::int n from public.commercial_invoices where tenant_id = $1`, [tenant1]))[0].n).toBe(0);
    expect((await db.q(`select count(*)::int n from public.commercial_subscriptions where tenant_id = $1`, [tenant1]))[0].n).toBe(0);
    expect((await db.q(`select count(*)::int n from public.tenant_usage_events where tenant_id = $1`, [tenant1]))[0].n).toBe(0);
    expect(await db.fails(`select public.get_tenant_commercial_overview($1)`, [tenant1])).toMatch(/Unauthorized/i);

    // Cross-tenant composite FK injection: contract owned by tenant1 cannot be attached to tenant2 subscription!
    await db.user(ADMIN_A);
    const [c1] = await db.q<any>(
      `select * from public.admin_create_tenant_contract($1, 'CTR-T1', 'Tenant1 Contract', now(), now() + interval '1 year', 1000000, 'Negotiated')`,
      [tenant1]
    );
    const [pubVer] = await db.q<{ id: string }>(`select id from public.pricing_product_versions where status = 'published' limit 1`);
    const fkErr = await db.fails(
      `select * from public.create_commercial_subscription($1, $2, $3, 0, 'internal', 'active')`,
      [tenant2, pubVer.id, c1.id]
    );
    expect(fkErr).toMatch(/fk_sub_contract_same_tenant|foreign key|must belong to tenant and be active/i);
  });

  it("allows anon SELECT on all 5 public catalog tables without permission error and hides drafts", async () => {
    await db.anon();
    const prods = await db.q<{ product_key: string; status: string }>(`select product_key, status from public.pricing_products`);
    expect(prods.every((p) => p.status === "active")).toBe(true);
    expect(prods.some((p) => p.product_key === "employer_enterprise")).toBe(false);

    const vers = await db.q<{ status: string }>(`select status from public.pricing_product_versions`);
    expect(vers.every((v) => v.status === "published")).toBe(true);

    // Verify no permission error on features, rate cards, and tiers for anon
    await db.q(`select id from public.commercial_features limit 5`);
    await db.q(`select id from public.pricing_rate_cards limit 5`);
    await db.q(`select id from public.pricing_tiers limit 5`);

    // Verify anon cannot call admin commercial control snapshot once platform_admins is populated
    const snapErr = await db.fails(`select public.admin_get_commercial_control_snapshot()`);
    expect(snapErr).toMatch(/Unauthorized/i);
  });

  it("blocks tenant self-serve paid plan activation, unpaid credit minting, and unauthorized reactivation", async () => {
    await db.admin();
    const [pubVer] = await db.q<{ id: string }>(
      `select v.id from public.pricing_product_versions v join public.pricing_products p on p.id = v.product_id where p.product_key = 'test_growth_pro' and v.status = 'published' order by v.version_number asc limit 1`
    );
    const [rc] = await db.q<{ id: string }>(
      `select id from public.pricing_rate_cards where product_version_id = $1 limit 1`,
      [pubVer.id]
    );

    // Tenant2 owner trying to grant themselves a 365-day trial -> denied
    await db.user(OWNER_2);
    const trialErr = await db.fails(
      `select * from public.create_commercial_subscription($1, $2, null, 365, 'internal', 'active')`,
      [tenant2, pubVer.id]
    );
    expect(trialErr).toMatch(/Unauthorized|trial/i);

    // Tenant2 owner self-selecting paid plan -> forced to 'pending' (NEVER self-activated!)
    const [pendingSub] = await db.q<any>(
      `select * from public.create_commercial_subscription($1, $2, null, 0, 'razorpay', 'active')`,
      [tenant2, pubVer.id]
    );
    expect(pendingSub.status).toBe("pending");

    // Tenant2 owner cannot attach credit packs/items directly to mint free credits
    const attachErr = await db.fails(
      `select * from public.attach_subscription_item($1, $2, $3, 100)`,
      [pendingSub.id, pubVer.id, rc.id]
    );
    expect(attachErr).toMatch(/Unauthorized/i);

    // Tenant2 owner cannot self-reactivate pending/suspended subscription to 'active'
    const reactivateErr = await db.fails(
      `select public.transition_subscription_status($1, 'active', 'self-activate')`,
      [pendingSub.id]
    );
    expect(reactivateErr).toMatch(/Unauthorized|cancellation/i);
  });

  it("preserves hybrid included quota before burning credits, avoids double-counting, deduplicates alerts, and caps cumulative GST credit notes", async () => {
    // 1. Grant 2 prepaid credits for recruitment.active_jobs to tenant1 (which already has hard_limit=2, used=1, reserved=1 -> let's release res1 first)
    await db.admin();
    const [res1Row] = await db.q<{ id: string }>(`select id from public.usage_quota_reservations where reservation_key = 'job-res-1'`);
    await db.q(`select public.release_tenant_quota($1, 'clean slate for hybrid test')`, [res1Row.id]);

    // tenant1 now has included=2, hard_limit=2, used=1, reserved=0. Grant 2 prepaid credits -> total remaining = 1 plan + 2 credits = 3
    await db.user(ADMIN_A);
    await db.q(
      `select public.admin_grant_usage_credits($1, 'recruitment.active_jobs', 2, 'Hybrid credit pack', 'purchase', null, now() + interval '30 days', 'grant-hybrid-1')`,
      [tenant1]
    );

    await db.user(OWNER_1);
    const [{ ent_before }] = await db.q<{ ent_before: any }>(
      `select public.resolve_tenant_entitlement($1, 'recruitment.active_jobs') as ent_before`,
      [tenant1]
    );
    expect(Number(ent_before.remaining_quantity)).toBe(3);
    expect(Number(ent_before.credit_balance)).toBe(2);

    // Consume 2nd included unit -> MUST NOT burn prepaid credits yet!
    const [h1] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'hybrid-1', 'job', 'h1', 600)`,
      [tenant1]
    );
    await db.q(`select public.commit_tenant_quota($1, 1, 'evt-hybrid-1')`, [h1.id]);

    const [{ ent_mid }] = await db.q<{ ent_mid: any }>(
      `select public.resolve_tenant_entitlement($1, 'recruitment.active_jobs') as ent_mid`,
      [tenant1]
    );
    expect(Number(ent_mid.used_quantity)).toBe(2);
    expect(Number(ent_mid.credit_balance)).toBe(2); // Credits untouched!
    expect(Number(ent_mid.remaining_quantity)).toBe(2);

    // Consume 3rd unit (1st credit unit) -> credit balance drops 2 -> 1, remaining drops 2 -> 1 (NO double-counting!), billable overage stays 0
    const [h2] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'hybrid-2', 'job', 'h2', 600)`,
      [tenant1]
    );
    await db.q(`select public.commit_tenant_quota($1, 1, 'evt-hybrid-2')`, [h2.id]);

    const [{ ent_after_credit }] = await db.q<{ ent_after_credit: any }>(
      `select public.resolve_tenant_entitlement($1, 'recruitment.active_jobs') as ent_after_credit`,
      [tenant1]
    );
    expect(Number(ent_after_credit.used_quantity)).toBe(3);
    expect(Number(ent_after_credit.credit_balance)).toBe(1);
    expect(Number(ent_after_credit.remaining_quantity)).toBe(1);
    expect(Number(ent_after_credit.overage_quantity)).toBe(0);

    // Lazy stale reservation reclamation: reserve last 1 unit, age its expires_at into the past,
    // then verify a fresh reserve_tenant_quota lazily expires it and succeeds!
    const [staleRes] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'hybrid-stale', 'job', 'hs', 60)`,
      [tenant1]
    );
    await db.admin();
    await db.q(`update public.usage_quota_reservations set expires_at = now() - interval '5 minutes' where id = $1`, [staleRes.id]);
    await db.user(OWNER_1);
    const [reclaimedRes] = await db.q<any>(
      `select * from public.reserve_tenant_quota($1, 'recruitment.active_jobs', 1, 'hybrid-reclaimed', 'job', 'hr', 600)`,
      [tenant1]
    );
    expect(reclaimedRes.status).toBe("reserved");
    await db.q(`select public.release_tenant_quota($1, 'done testing lazy expiry')`, [reclaimedRes.id]);

    // 2. Verify usage alerts were deduplicated (no duplicate 100% notification for OWNER_1 in same period)
    await db.admin();
    const [{ dupAlerts }] = await db.q<{ dupAlerts: number }>(
      `select count(*)::int as "dupAlerts" from (
         select user_id, data->>'dedupe_key' from public.notifications
         where user_id = $1 and data ? 'dedupe_key'
         group by 1, 2 having count(*) > 1
       ) d`,
      [OWNER_1]
    );
    expect(dupAlerts).toBe(0);

    // 3. Verify cumulative credit notes cannot exceed original invoice total & GST reversal sums cleanly
    const [origInv] = await db.q<{ id: string; total_minor: string }>(`select id, total_minor from public.commercial_invoices where id = $1`, [invoiceId]);
    const [cn1] = await db.q<{ id: string; taxable_minor: string; cgst_minor: string; sgst_minor: string; tax_minor: string; total_minor: string }>(
      `select id, taxable_minor, cgst_minor, sgst_minor, tax_minor, total_minor from public.commercial_invoices where credit_note_for_invoice_id = $1 limit 1`,
      [invoiceId]
    );
    expect(Number(cn1.taxable_minor) + Number(cn1.tax_minor)).toBe(Number(cn1.total_minor));
    expect(Number(cn1.cgst_minor) + Number(cn1.sgst_minor)).toBe(Number(cn1.tax_minor));
    expect(Number(cn1.cgst_minor)).toBeLessThan(0);

    // Trying to credit full original total again -> blocked by cumulative cap!
    await db.user(ADMIN_A);
    const overCnErr = await db.fails(
      `select public.issue_commercial_credit_note($1, $2, 'Over-refund attempt')`,
      [invoiceId, Number(origInv.total_minor)]
    );
    expect(overCnErr).toMatch(/Cumulative credit notes/i);

    // Trying to issue a credit note against a credit note -> blocked!
    const nestedCnErr = await db.fails(
      `select public.issue_commercial_credit_note($1, 1000, 'Nested CN')`,
      [cn1.id]
    );
    expect(nestedCnErr).toMatch(/another credit note/i);

    // 4. Cross-tenant payment order reconciliation blocked
    await db.user(OWNER_2);
    const [t2Order] = await db.q<any>(
      `select * from public.create_payment_order('wallet_topup', null, null, 'Maharashtra', null, 't2-cross-ord', 'razorpay', 500)`
    );
    await db.admin();
    await db.q(`select public.fulfill_payment_order($1, 'pay_rzp_t2_cross')`, [t2Order.id]);
    const crossPayErr = await db.fails(
      `select * from public.apply_payment_order_to_invoice($1, $2)`,
      [invoiceId, t2Order.id]
    );
    expect(crossPayErr).toMatch(/does not belong to invoice tenant/i);
  });
});
