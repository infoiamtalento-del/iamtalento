-- =====================================================================
-- PHASE 1: Multi-Tenant Identity, Membership Lifecycle & Scoped Multi-Role RBAC
-- Migration: 20261208100100_phase1_multitenant_rbac.sql
--
-- Builds on Stage 2 (orgs_roles_v2) additively:
--   1. Canonical 1:1 employers.tenant_id uniqueness + membership lifecycle columns.
--   2. Scoped multi-role tenant RBAC (tenant_roles, tenant_role_permission_grants,
--      membership_role_assignments with tenant/department/job scope + expiry).
--   3. Granular platform staff RBAC (platform_staff_roles, platform_role_permissions,
--      has_platform_permission(), synchronized with platform_admins).
--   4. Multi-tenant server-side active tenant resolution (resolve_active_tenant)
--      & upgraded get_my_context() returning memberships[] + active permissions.
--   5. Support preview / audited JIT support sessions table (support_preview_sessions).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Normalize employers <-> tenant_organizations & membership lifecycle
-- ---------------------------------------------------------------------
create unique index if not exists uq_employers_tenant_id
  on public.employers(tenant_id)
  where tenant_id is not null;

alter table public.tenant_memberships
  add column if not exists status text not null default 'active'
    check (status in ('active', 'suspended', 'removed')),
  add column if not exists billable_seat boolean not null default true,
  add column if not exists department text,
  add column if not exists deactivated_at timestamptz,
  add column if not exists updated_at timestamptz not null default now();

create index if not exists idx_tenant_memberships_tenant_status
  on public.tenant_memberships(tenant_id, status);

drop trigger if exists tenant_memberships_updated_at on public.tenant_memberships;
create trigger tenant_memberships_updated_at
  before update on public.tenant_memberships
  for each row execute function public.update_updated_at();

-- Extend tenant_role_permissions with commercial/white-label permission keys
insert into public.tenant_role_permissions (role, permission) values
  ('owner', 'commercial.usage.view'),
  ('owner', 'commercial.addons.purchase'),
  ('owner', 'commercial.invoices.view'),
  ('owner', 'brand.manage'),
  ('owner', 'sso.manage'),
  ('admin', 'commercial.usage.view'),
  ('admin', 'commercial.addons.purchase'),
  ('admin', 'commercial.invoices.view'),
  ('admin', 'brand.manage'),
  ('viewer', 'commercial.usage.view'),
  ('viewer', 'commercial.invoices.view')
on conflict (role, permission) do nothing;

-- ---------------------------------------------------------------------
-- 2. Scoped Multi-Role Tenant RBAC
-- ---------------------------------------------------------------------
create table if not exists public.tenant_roles (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid references public.tenant_organizations(id) on delete cascade,
  role_key text not null,
  display_name text not null,
  description text,
  is_system boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists uq_tenant_roles_system_key
  on public.tenant_roles(role_key)
  where tenant_id is null;

create unique index if not exists uq_tenant_roles_custom_key
  on public.tenant_roles(tenant_id, role_key)
  where tenant_id is not null;

alter table public.tenant_roles enable row level security;

drop policy if exists "Authenticated read system or own tenant roles" on public.tenant_roles;
create policy "Authenticated read system or own tenant roles" on public.tenant_roles
  for select to authenticated
  using (
    tenant_id is null
    or public.is_tenant_member(tenant_id)
    or public.can_access_super_admin()
  );

drop policy if exists "Tenant admins manage custom tenant roles" on public.tenant_roles;
create policy "Tenant admins manage custom tenant roles" on public.tenant_roles
  for all to authenticated
  using (
    (tenant_id is not null and not is_system and public.has_tenant_permission(tenant_id, 'team.manage'))
    or public.can_access_super_admin()
  )
  with check (
    (tenant_id is not null and not is_system and public.has_tenant_permission(tenant_id, 'team.manage'))
    or public.can_access_super_admin()
  );

create table if not exists public.tenant_role_permission_grants (
  role_id uuid not null references public.tenant_roles(id) on delete cascade,
  permission text not null,
  created_at timestamptz not null default now(),
  primary key (role_id, permission)
);

alter table public.tenant_role_permission_grants enable row level security;

drop policy if exists "Read grants for visible tenant roles" on public.tenant_role_permission_grants;
create policy "Read grants for visible tenant roles" on public.tenant_role_permission_grants
  for select to authenticated
  using (
    exists (
      select 1 from public.tenant_roles r
      where r.id = role_id
        and (r.tenant_id is null or public.is_tenant_member(r.tenant_id) or public.can_access_super_admin())
    )
  );

create table if not exists public.membership_role_assignments (
  id uuid primary key default gen_random_uuid(),
  membership_id uuid not null references public.tenant_memberships(id) on delete cascade,
  role_id uuid not null references public.tenant_roles(id) on delete cascade,
  scope_type text not null default 'tenant' check (scope_type in ('tenant', 'department', 'job')),
  scope_id uuid,
  expires_at timestamptz,
  assigned_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  check ((scope_type = 'tenant' and scope_id is null) or (scope_type <> 'tenant' and scope_id is not null))
);

create index if not exists idx_membership_role_assignments_member
  on public.membership_role_assignments(membership_id, scope_type, scope_id);

alter table public.membership_role_assignments enable row level security;

drop policy if exists "Read own or tenant membership role assignments" on public.membership_role_assignments;
create policy "Read own or tenant membership role assignments" on public.membership_role_assignments
  for select to authenticated
  using (
    exists (
      select 1 from public.tenant_memberships m
      where m.id = membership_id
        and (m.user_id = auth.uid() or public.is_tenant_member(m.tenant_id) or public.can_access_super_admin())
    )
  );

-- Seed system tenant role templates (including dedicated billing_admin)
insert into public.tenant_roles (tenant_id, role_key, display_name, description, is_system) values
  (null, 'owner', 'Organization Owner', 'Full organizational, billing, security, and team ownership.', true),
  (null, 'admin', 'Organization Admin', 'Hiring, operations, team management, and billing visibility.', true),
  (null, 'billing_admin', 'Billing Administrator', 'Plan management, invoices, usage alerts, and add-on purchases.', true),
  (null, 'recruiter', 'Recruiter', 'Jobs, ATS pipeline, interviews, talent search, and unlocks.', true),
  (null, 'hiring_manager', 'Hiring Manager', 'Department/job-scoped pipeline, interviews, and assessment invites.', true),
  (null, 'interviewer', 'Interviewer', 'Assigned interview scorecards and candidate interview feedback.', true),
  (null, 'viewer', 'Read-Only Analyst', 'Read-only pipeline, usage, and billing visibility.', true)
on conflict (role_key) where tenant_id is null do nothing;

-- Sync system role grants from tenant_role_permissions + billing_admin grants
insert into public.tenant_role_permission_grants (role_id, permission)
select r.id, p.permission
from public.tenant_roles r
join public.tenant_role_permissions p on p.role = r.role_key
where r.tenant_id is null and r.is_system = true
on conflict do nothing;

insert into public.tenant_role_permission_grants (role_id, permission)
select r.id, perm
from public.tenant_roles r,
unnest(array[
  'billing.view',
  'billing.manage',
  'commercial.usage.view',
  'commercial.addons.purchase',
  'commercial.invoices.view'
]) as perm
where r.tenant_id is null and r.role_key = 'billing_admin'
on conflict do nothing;

-- Ensure billing_admin (and any role with billing.view) can read tenant monetary wallets & ledger entries
drop policy if exists "Tenant billing reads tenant wallet" on public.wallet_accounts;
create policy "Tenant billing reads tenant wallet" on public.wallet_accounts
  for select to authenticated
  using (owner_type = 'tenant' and tenant_id is not null and public.has_tenant_permission(tenant_id, 'billing.view'));

drop policy if exists "Tenant billing reads tenant ledger" on public.wallet_ledger_entries;
create policy "Tenant billing reads tenant ledger" on public.wallet_ledger_entries
  for select to authenticated
  using (exists (
    select 1 from public.wallet_accounts w
    where w.id = wallet_id
      and w.owner_type = 'tenant'
      and w.tenant_id is not null
      and public.has_tenant_permission(w.tenant_id, 'billing.view')
  ));

-- ---------------------------------------------------------------------
-- 3. Granular Platform Staff RBAC (Commercial Control Plane Governance)
-- ---------------------------------------------------------------------
create table if not exists public.platform_staff_roles (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  role_key text not null check (role_key in (
    'super_admin',
    'finance_admin',
    'pricing_approver',
    'recruitment_admin',
    'support_admin',
    'security_auditor'
  )),
  department text not null default 'Platform Operations',
  status text not null default 'active' check (status in ('active', 'suspended')),
  granted_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, role_key)
);

alter table public.platform_staff_roles enable row level security;

drop policy if exists "Platform staff read staff roles" on public.platform_staff_roles;
create policy "Platform staff read staff roles" on public.platform_staff_roles
  for select to authenticated
  using (user_id = auth.uid() or public.can_access_super_admin());

create table if not exists public.platform_role_permissions (
  role_key text not null,
  permission text not null,
  primary key (role_key, permission)
);

alter table public.platform_role_permissions enable row level security;

drop policy if exists "Authenticated read platform role permissions" on public.platform_role_permissions;
create policy "Authenticated read platform role permissions" on public.platform_role_permissions
  for select to authenticated
  using (true);

insert into public.platform_role_permissions (role_key, permission) values
  -- Super Admin (full control)
  ('super_admin', 'platform.catalog.read'),
  ('super_admin', 'platform.catalog.write'),
  ('super_admin', 'platform.pricing.write'),
  ('super_admin', 'platform.pricing.validate'),
  ('super_admin', 'platform.pricing.simulate'),
  ('super_admin', 'platform.pricing.publish'),
  ('super_admin', 'platform.tenant.commercial.read'),
  ('super_admin', 'platform.entitlement.override'),
  ('super_admin', 'platform.usage.read'),
  ('super_admin', 'platform.billing.adjust'),
  ('super_admin', 'platform.subscription.manage'),
  ('super_admin', 'platform.support.preview'),
  ('super_admin', 'platform.audit.read'),
  ('super_admin', 'platform.staff.manage'),
  -- Finance Admin
  ('finance_admin', 'platform.catalog.read'),
  ('finance_admin', 'platform.pricing.write'),
  ('finance_admin', 'platform.pricing.validate'),
  ('finance_admin', 'platform.pricing.simulate'),
  ('finance_admin', 'platform.tenant.commercial.read'),
  ('finance_admin', 'platform.usage.read'),
  ('finance_admin', 'platform.billing.adjust'),
  ('finance_admin', 'platform.subscription.manage'),
  ('finance_admin', 'platform.audit.read'),
  -- Pricing Approver (second-person publish & contract approval)
  ('pricing_approver', 'platform.catalog.read'),
  ('pricing_approver', 'platform.pricing.validate'),
  ('pricing_approver', 'platform.pricing.simulate'),
  ('pricing_approver', 'platform.pricing.publish'),
  ('pricing_approver', 'platform.tenant.commercial.read'),
  ('pricing_approver', 'platform.audit.read'),
  -- Support Admin (read-only tenant inspection + preview)
  ('support_admin', 'platform.catalog.read'),
  ('support_admin', 'platform.tenant.commercial.read'),
  ('support_admin', 'platform.usage.read'),
  ('support_admin', 'platform.support.preview'),
  -- Security Auditor (read-only audit & inspection)
  ('security_auditor', 'platform.catalog.read'),
  ('security_auditor', 'platform.tenant.commercial.read'),
  ('security_auditor', 'platform.usage.read'),
  ('security_auditor', 'platform.audit.read')
on conflict do nothing;

create or replace function public.has_platform_permission(p_perm text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    auth.role() = 'service_role'
    or public.can_access_super_admin()
    or exists (
      select 1
      from public.platform_staff_roles sr
      join public.platform_role_permissions rp on rp.role_key = sr.role_key
      where sr.user_id = auth.uid()
        and sr.status = 'active'
        and rp.permission = p_perm
    )
$$;
revoke all on function public.has_platform_permission(text) from public;
grant execute on function public.has_platform_permission(text) to authenticated;

-- ---------------------------------------------------------------------
-- 4. Upgrade Tenant Membership & Scoped Permission Evaluators
-- ---------------------------------------------------------------------
create or replace function public.is_tenant_member(_tenant uuid, _roles text[] default null)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select _tenant is not null and exists (
    select 1
    from public.tenant_memberships m
    where m.tenant_id = _tenant
      and m.user_id = auth.uid()
      and m.status = 'active'
      and (
        _roles is null
        or m.role = any(_roles)
        or exists (
          select 1
          from public.membership_role_assignments mra
          join public.tenant_roles tr on tr.id = mra.role_id
          where mra.membership_id = m.id
            and (mra.expires_at is null or mra.expires_at > now())
            and tr.role_key = any(_roles)
        )
      )
  )
$$;

create or replace function public.has_tenant_permission(_tenant uuid, _perm text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _m public.tenant_memberships;
begin
  if _uid is null or _tenant is null or _perm is null then return false; end if;
  if public.is_admin() then return true; end if;

  select * into _m
  from public.tenant_memberships m
  where m.tenant_id = _tenant
    and m.user_id = _uid
    and m.status = 'active';

  if not found then return false; end if;

  -- Check primary legacy role
  if exists (
    select 1 from public.tenant_role_permissions p
    where p.role = _m.role and p.permission = _perm
  ) then
    return true;
  end if;

  -- Check additional tenant-scoped role assignments (non-expired)
  return exists (
    select 1
    from public.membership_role_assignments mra
    join public.tenant_role_permission_grants g on g.role_id = mra.role_id
    where mra.membership_id = _m.id
      and mra.scope_type = 'tenant'
      and (mra.expires_at is null or mra.expires_at > now())
      and g.permission = _perm
  );
end $$;

create or replace function public.has_tenant_scoped_permission(
  p_tenant uuid,
  p_perm text,
  p_scope_type text default 'tenant',
  p_scope_id uuid default null
)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _m public.tenant_memberships;
begin
  if _uid is null or p_tenant is null or p_perm is null then return false; end if;
  if public.has_tenant_permission(p_tenant, p_perm) then return true; end if;

  select * into _m
  from public.tenant_memberships m
  where m.tenant_id = p_tenant
    and m.user_id = _uid
    and m.status = 'active';

  if not found then return false; end if;

  return exists (
    select 1
    from public.membership_role_assignments mra
    join public.tenant_role_permission_grants g on g.role_id = mra.role_id
    where mra.membership_id = _m.id
      and (mra.expires_at is null or mra.expires_at > now())
      and g.permission = p_perm
      and (
        mra.scope_type = 'tenant'
        or (mra.scope_type = p_scope_type and mra.scope_id = p_scope_id)
      )
  );
end $$;
revoke all on function public.has_tenant_scoped_permission(uuid, text, text, uuid) from public, anon;
grant execute on function public.has_tenant_scoped_permission(uuid, text, text, uuid) to authenticated;

-- Multi-tenant server-side active tenant resolver (never trusts client without active membership)
create or replace function public.resolve_active_tenant(
  p_tenant_id uuid default null,
  p_perm text default null
)
returns uuid
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _t uuid;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;

  if p_tenant_id is not null then
    if not public.is_admin() and not exists (
      select 1 from public.tenant_memberships m
      where m.tenant_id = p_tenant_id and m.user_id = _uid and m.status = 'active'
    ) then
      raise exception 'Unauthorized: no active membership in requested organization' using errcode = '42501';
    end if;
    _t := p_tenant_id;
  else
    select e.tenant_id into _t
    from public.employers e
    join public.tenant_memberships m on m.tenant_id = e.tenant_id and m.user_id = _uid and m.status = 'active'
    where e.user_id = _uid and e.tenant_id is not null
    limit 1;

    if _t is null then
      select m.tenant_id into _t
      from public.tenant_memberships m
      where m.user_id = _uid and m.status = 'active'
      order by (m.role = 'owner') desc, m.created_at asc
      limit 1;
    end if;
  end if;

  if _t is null then
    raise exception 'Tenant organization not found' using errcode = 'P0002';
  end if;

  if p_perm is not null and not public.has_tenant_permission(_t, p_perm) then
    raise exception 'Unauthorized: % permission required', p_perm using errcode = '42501';
  end if;

  return _t;
end $$;
revoke all on function public.resolve_active_tenant(uuid, text) from public, anon;
grant execute on function public.resolve_active_tenant(uuid, text) to authenticated;

-- Assign scoped secondary role to an active tenant member
create or replace function public.assign_member_scoped_role(
  p_tenant uuid,
  p_user uuid,
  p_role_key text,
  p_scope_type text default 'tenant',
  p_scope_id uuid default null,
  p_expires_at timestamptz default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _m_id uuid;
  _role_id uuid;
  _assign_id uuid;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  if not public.has_tenant_permission(p_tenant, 'team.manage') then
    raise exception 'Unauthorized: team.manage permission required' using errcode = '42501';
  end if;

  select id into _m_id
  from public.tenant_memberships
  where tenant_id = p_tenant and user_id = p_user and status = 'active';
  if _m_id is null then
    raise exception 'Active tenant member not found' using errcode = 'P0002';
  end if;

  select id into _role_id
  from public.tenant_roles
  where role_key = p_role_key and (tenant_id = p_tenant or tenant_id is null)
  order by (tenant_id = p_tenant) desc
  limit 1;
  if _role_id is null then
    raise exception 'Role % not found', p_role_key using errcode = '22023';
  end if;

  -- Prevent vertical privilege escalation: only tenant owners or platform admins can assign 'owner'
  if p_role_key = 'owner' and not public.is_admin() and not public.is_tenant_member(p_tenant, array['owner']) then
    raise exception 'Unauthorized: only an organization owner may assign the owner role' using errcode = '42501';
  end if;

  -- Prevent granting any permission the caller does not themselves hold in this tenant
  if not public.is_admin() and not public.is_tenant_member(p_tenant, array['owner']) then
    if exists (
      select 1
      from public.tenant_role_permission_grants g
      where g.role_id = _role_id
        and not public.has_tenant_permission(p_tenant, g.permission)
    ) then
      raise exception 'Unauthorized: cannot assign a role containing permissions you do not hold' using errcode = '42501';
    end if;
  end if;

  -- Prevent cross-tenant job scope injection
  if p_scope_type = 'job' then
    if not exists (
      select 1 from public.employer_job_openings j
      where j.id = p_scope_id and j.tenant_id = p_tenant
    ) then
      raise exception 'Invalid job scope: job does not belong to this organization' using errcode = '22023';
    end if;
  end if;

  -- Deduplicate identical (membership, role, scope_type, scope_id) assignment by refreshing expiry
  select id into _assign_id
  from public.membership_role_assignments
  where membership_id = _m_id
    and role_id = _role_id
    and scope_type = p_scope_type
    and scope_id is not distinct from p_scope_id
  limit 1;

  if _assign_id is not null then
    update public.membership_role_assignments
    set expires_at = p_expires_at, assigned_by = _uid
    where id = _assign_id;
  else
    insert into public.membership_role_assignments (
      membership_id, role_id, scope_type, scope_id, expires_at, assigned_by
    )
    values (_m_id, _role_id, p_scope_type, p_scope_id, p_expires_at, _uid)
    returning id into _assign_id;
  end if;

  perform public.log_audit(
    p_tenant, 'rbac.scoped_role_assigned', 'membership_role_assignments', _assign_id::text,
    jsonb_build_object('user_id', p_user, 'role_key', p_role_key, 'scope_type', p_scope_type, 'scope_id', p_scope_id, 'expires_at', p_expires_at)
  );
  return _assign_id;
end $$;
revoke all on function public.assign_member_scoped_role(uuid, uuid, text, text, uuid, timestamptz) from public, anon;
grant execute on function public.assign_member_scoped_role(uuid, uuid, text, text, uuid, timestamptz) to authenticated;

-- Update accept_invite() to honor configurable allow_dual_candidate_employer flag
create or replace function public.accept_invite(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  _uid uuid := auth.uid();
  _caller_email text;
  _hash text;
  _inv public.tenant_invites;
  _has_employee boolean;
  _allow_dual boolean := false;
begin
  if _uid is null then raise exception 'Not authenticated' using errcode = '28000'; end if;
  perform public.require_verified_email();

  _hash := encode(digest(p_token, 'sha256'), 'hex');

  select * into _inv
  from public.tenant_invites
  where token_hash = _hash
    and accepted_at is null
    and revoked_at is null
    and expires_at > now();

  if not found then
    raise exception 'Invite is invalid, expired, or revoked' using errcode = '22023';
  end if;

  select lower(email) into _caller_email from public.profiles where id = _uid;
  if _caller_email is distinct from lower(_inv.email) then
    raise exception 'This invite was issued to %', _inv.email using errcode = '42501';
  end if;

  select coalesce((value #>> '{}')::boolean, false) into _allow_dual
  from public.platform_settings where key = 'allow_dual_candidate_employer';

  if not _allow_dual then
    select exists (
      select 1 from public.user_roles where user_id = _uid and role = 'employee'
    ) into _has_employee;
    if _has_employee then
      raise exception 'Account already has an employee role. Use a dedicated employer account.' using errcode = '42501';
    end if;
  end if;

  insert into public.tenant_memberships (tenant_id, user_id, role, status)
  values (_inv.tenant_id, _uid, _inv.role, 'active')
  on conflict (tenant_id, user_id) do update set role = excluded.role, status = 'active', deactivated_at = null;

  insert into public.user_roles (user_id, role)
  values (_uid, 'employer')
  on conflict (user_id, role) do nothing;

  update public.tenant_invites set accepted_at = now() where id = _inv.id;

  perform public.log_audit(
    _inv.tenant_id, 'accept_invite', 'tenant_memberships', _uid::text,
    jsonb_build_object('role', _inv.role, 'email', _caller_email)
  );

  return jsonb_build_object('success', true, 'tenant_id', _inv.tenant_id, 'role', _inv.role);
end $$;

-- Upgrade get_my_context() to return full active memberships[] array + tenant details
create or replace function public.get_my_context()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  _uid uuid := auth.uid();
  _jwt jsonb := coalesce(auth.jwt(), '{}'::jsonb);
  _prof public.profiles;
  _role text;
  _is_admin boolean := false;
  _aal text := coalesce(_jwt ->> 'aal', 'aal1');
  _employer jsonb := null;
  _emp_row public.employers;
  _tenant jsonb := null;
  _memberships jsonb := '[]'::jsonb;
  _flags jsonb := '{}'::jsonb;
  _email_verified boolean := false;
begin
  if _uid is null then
    return jsonb_build_object('authenticated', false);
  end if;

  select * into _prof from public.profiles where id = _uid;
  _email_verified := (_prof.email_verified_at is not null) or public.is_admin();

  select role::text into _role from public.user_roles where user_id = _uid order by created_at desc limit 1;
  _role := coalesce(_role, 'employee');
  _is_admin := public.is_admin();

  if _role = 'employer' or _is_admin then
    select * into _emp_row from public.employers where user_id = _uid;
    if found then
      _employer := jsonb_build_object(
        'id', _emp_row.id,
        'company_name', _emp_row.company_name,
        'contact_name', _emp_row.contact_name,
        'official_email', _emp_row.official_email,
        'verification_status', _emp_row.verification_status,
        'verified_domain', _emp_row.verified_domain,
        'tenant_id', _emp_row.tenant_id
      );
    end if;
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'id', t.id,
      'name', t.name,
      'slug', t.slug,
      'role', m.role,
      'plan', t.plan,
      'tier', t.tier,
      'is_active', t.is_active,
      'permissions', coalesce((
        select array_agg(distinct perm) from (
          select p.permission as perm
          from public.tenant_role_permissions p
          where p.role = m.role
          union
          select g.permission as perm
          from public.membership_role_assignments mra
          join public.tenant_role_permission_grants g on g.role_id = mra.role_id
          where mra.membership_id = m.id
            and mra.scope_type = 'tenant'
            and (mra.expires_at is null or mra.expires_at > now())
        ) perms
      ), '{}'::text[])
    ) order by (m.role = 'owner') desc, m.created_at asc
  ), '[]'::jsonb)
  into _memberships
  from public.tenant_memberships m
  join public.tenant_organizations t on t.id = m.tenant_id
  where m.user_id = _uid and m.status = 'active';

  if jsonb_array_length(_memberships) > 0 then
    _tenant := _memberships -> 0;
  end if;

  _flags := jsonb_build_object(
    'deletion_requested', (_prof.deletion_requested_at is not null),
    'deletion_requested_at', _prof.deletion_requested_at
  );

  return jsonb_build_object(
    'authenticated', true,
    'user_id', _uid,
    'email', _prof.email,
    'email_verified', _email_verified,
    'email_verified_at', _prof.email_verified_at,
    'role', _role,
    'is_admin', _is_admin,
    'aal', _aal,
    'employer', _employer,
    'tenant', _tenant,
    'memberships', _memberships,
    'profile_completion', coalesce(_prof.profile_completion, 0),
    'onboarding_completed', coalesce(_prof.onboarding_completed, false),
    'full_name', coalesce(_prof.full_name, ''),
    'phone', _prof.phone,
    'flags', _flags
  );
end $$;

-- ---------------------------------------------------------------------
-- 5. Audited Support Preview & Time-Boxed Support Sessions
--    (Replaces unsafe client-only Impersonate button)
-- ---------------------------------------------------------------------
create table if not exists public.support_preview_sessions (
  id uuid primary key default gen_random_uuid(),
  actor_user_id uuid references auth.users(id) on delete set null,
  subject_user_id uuid references auth.users(id) on delete set null,
  tenant_id uuid references public.tenant_organizations(id) on delete set null,
  mode text not null check (mode in ('org_preview', 'user_preview', 'support_session')),
  read_only boolean not null default true,
  reason text not null,
  ticket_reference text,
  started_at timestamptz not null default now(),
  expires_at timestamptz not null,
  ended_at timestamptz,
  check (expires_at > started_at),
  check (mode <> 'support_session' or ticket_reference is not null)
);

alter table public.support_preview_sessions enable row level security;

drop policy if exists "Platform staff read support preview sessions" on public.support_preview_sessions;
create policy "Platform staff read support preview sessions" on public.support_preview_sessions
  for select to authenticated
  using (public.has_platform_permission('platform.support.preview') or public.has_platform_permission('platform.audit.read'));

create or replace function public.start_support_preview_session(
  p_mode text,
  p_subject_user_id uuid default null,
  p_tenant_id uuid default null,
  p_reason text default null,
  p_ticket_reference text default null,
  p_duration_minutes int default 30
)
returns public.support_preview_sessions
language plpgsql
security definer
set search_path = public
as $$
declare
  _row public.support_preview_sessions;
  _mins int := least(greatest(coalesce(p_duration_minutes, 30), 5), 120);
begin
  if not public.has_platform_permission('platform.support.preview') then
    raise exception 'Unauthorized: platform.support.preview permission required' using errcode = '42501';
  end if;
  if length(trim(coalesce(p_reason, ''))) < 5 then
    raise exception 'A descriptive reason (min 5 chars) is required for support preview' using errcode = '22023';
  end if;
  if p_mode = 'support_session' then
    perform public.require_aal2();
    if length(trim(coalesce(p_ticket_reference, ''))) < 2 then
      raise exception 'A support ticket reference is required for delegated support sessions' using errcode = '22023';
    end if;
  end if;

  insert into public.support_preview_sessions (
    actor_user_id, subject_user_id, tenant_id, mode, read_only, reason, ticket_reference, expires_at
  )
  values (
    auth.uid(),
    p_subject_user_id,
    p_tenant_id,
    p_mode,
    (p_mode <> 'support_session'),
    trim(p_reason),
    nullif(trim(coalesce(p_ticket_reference, '')), ''),
    now() + make_interval(mins => _mins)
  )
  returning * into _row;

  perform public.log_audit(
    p_tenant_id,
    'support.' || p_mode || '_started',
    'support_preview_sessions',
    _row.id::text,
    jsonb_build_object('subject_user_id', p_subject_user_id, 'reason', trim(p_reason), 'ticket', p_ticket_reference, 'read_only', _row.read_only)
  );
  return _row;
end $$;
revoke all on function public.start_support_preview_session(text, uuid, uuid, text, text, int) from public, anon;
grant execute on function public.start_support_preview_session(text, uuid, uuid, text, text, int) to authenticated;
