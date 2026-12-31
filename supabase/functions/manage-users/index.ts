
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};

// Keep in sync with src/components/Sidebar/sidebarConfig.js ASSIGNABLE_ADMIN_PERMISSIONS.
// Re-declared here (rather than imported) because Edge Functions run in a
// separate Deno bundle from the Vite frontend and can't share a source file.
const ASSIGNABLE_PERMISSION_KEYS = [
  'users',
  'dealers',
  'orders',
  'invoices',
  'payments',
  'outstanding',
  'schemes',
  'dealerUnlocking',
  'cvrCustomer', // Customer Requisition page (was 'customerRequisition' for both)
  'cvrVendor', // Vendor Requisition page
  'itPeripherals',
  'warranty',
  'documents',
  'queries',
  'complaints',
  'expense',
  'visitingCard',
  'notifications',
  'duroshop',
  'reports',
  'auditLogs',
  'simulator',
  'settings',
];
// Keep this list in step with SIDEBAR_FEATURES in
// employee-frontend/src/components/Sidebar/sidebarConfig.js. A key missing
// here is dropped on save without any error, so the feature never shows.

const DEFAULT_PASSWORD = 'Test@123';


const DEALER_LOGIN_DOMAIN = 'dealers.duroply.local';

const EMPLOYEE_LOGIN_DOMAIN = 'employees.duroply.local';
// New Employees log in with their work email and this password, and must set their own on first
// login (app_metadata.must_change_password; see functions/employee-change-password).
const EMPLOYEE_DEFAULT_PASSWORD = 'Duro@123';
const EMPLOYEE_ID_PATTERN = /^[A-Z0-9._-]+$/;

function normalizeEmployeeId(id: unknown) {
  return String(id ?? '').trim().toUpperCase();
}

function employeeLoginEmail(id: string) {
  return `${id.toLowerCase()}@${EMPLOYEE_LOGIN_DOMAIN}`;
}

function normalizeDealerCode(code: unknown) {
  return String(code ?? '').trim().toUpperCase();
}

function dealerLoginEmail(code: string) {
  return `${code.toLowerCase()}@${DEALER_LOGIN_DOMAIN}`;
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS_HEADERS, 'Content-Type': 'application/json' },
  });
}

function cleanPermissions(permissions: unknown): string[] {
  if (!Array.isArray(permissions)) return [];
  return permissions.filter((p) => ASSIGNABLE_PERMISSION_KEYS.includes(p));
}

async function createLogin(
  admin: ReturnType<typeof createClient>,
  { role, name, email, profileEmail, mobile, password, permissions, dealerCode, employeeId, branchId, reportingManager }:
    {
      role: 'ADMIN' | 'DEALER';
      name: string;
      email: string;
      // Shown in profiles.email when it differs from the login email (an
      // Employee's real work email; the login uses the internal address).
      profileEmail?: string | null;
      mobile?: string | null;
      password?: string;
      permissions?: unknown;
      dealerCode?: string;
      employeeId?: string;
      branchId?: number | null;
      reportingManager?: string | null;
    }
) {
  const normalizedEmail = String(email).toLowerCase().trim();

  let userId: string;
  let adopted = false;
  const { data: created, error: createError } = await admin.auth.admin.createUser({
    email: normalizedEmail,
    password: password || DEFAULT_PASSWORD,
    email_confirm: true,
  });
  if (createError) {
    if (!/already (been )?registered|already exists/i.test(createError.message)) {
      return { ok: false as const, message: createError.message };
    }
    // The login exists in Auth. If it also has a profile, the person really
    // has a login. If not, an earlier run stopped between the two steps, so
    // finish it: set the password and add the missing profile.
    const existingId = await findAuthUserId(admin, normalizedEmail);
    if (!existingId) return { ok: false as const, message: createError.message };
    const { data: existingProfile } = await admin.from('profiles').select('id').eq('id', existingId).maybeSingle();
    if (existingProfile) return { ok: false as const, message: 'This login already exists.' };
    const { error: resetError } = await admin.auth.admin.updateUserById(existingId, {
      password: password || DEFAULT_PASSWORD,
      email_confirm: true,
    });
    if (resetError) return { ok: false as const, message: resetError.message };
    userId = existingId;
    adopted = true;
  } else {
    userId = created.user.id;
  }

  const { error: profileError } = await admin.from('profiles').insert({
    id: userId,
    email: profileEmail ? String(profileEmail).toLowerCase().trim() : normalizedEmail,
    name,
    mobile_number: mobile || null,
    role,
    permissions: role === 'ADMIN' ? cleanPermissions(permissions) : [],
    dealer_code: role === 'DEALER' ? dealerCode : null,
    employee_id: role === 'ADMIN' && employeeId ? employeeId : null,
    selling_branch_id: branchId ?? null,
    reporting_manager: reportingManager || null,
    status: 'ACTIVE',
  });
  if (profileError) {
    // Roll back the auth user so a failed profile insert never leaves a
    // login that can authenticate but has no profile row (AuthContext.jsx
    // treats that as "contact the administrator" -- better to not create it
    // at all).
    // An adopted login existed before this call, so it is left as it was.
    if (!adopted) await admin.auth.admin.deleteUser(userId);
    if (profileError.code === '23505' && /profiles_email_key/.test(profileError.message)) {
      // Say who already holds the email, so it can be fixed instead of guessed at.
      const shownEmail = profileEmail ? String(profileEmail).toLowerCase().trim() : normalizedEmail;
      const { data: holder } = await admin
        .from('profiles')
        .select('name, role, employee_id, dealer_code, status')
        .eq('email', shownEmail)
        .maybeSingle();
      if (holder) {
        const who = holder.employee_id || holder.dealer_code || holder.role;
        return {
          ok: false as const,
          message: `${shownEmail} is already used by ${holder.name} (${who}, ${String(holder.status).toLowerCase()}). Use a different email, or change it on that login first.`,
        };
      }
    }
    return { ok: false as const, message: profileError.message };
  }

  return { ok: true as const, email: normalizedEmail, id: userId };
}

// Auth user ids by email. Read once per request (all pages), then reused, so
// 800 orphan logins cost a few list calls and not 800.
const authUserIds = new WeakMap<object, Promise<Map<string, string>>>();

function findAuthUserId(admin: ReturnType<typeof createClient>, email: string) {
  let loaded = authUserIds.get(admin);
  if (!loaded) {
    loaded = (async () => {
      const byEmail = new Map<string, string>();
      for (let page = 1; ; page++) {
        const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 1000 });
        if (error) throw error;
        for (const user of data.users) if (user.email) byEmail.set(user.email.toLowerCase(), user.id);
        if (data.users.length < 1000) break;
      }
      return byEmail;
    })();
    authUserIds.set(admin, loaded);
  }
  return loaded.then((byEmail) => byEmail.get(email));
}

// A Dealer login is always created from its dealer_directory row: the code
// becomes the login, and name/mobile come from the master data, so a Super
// Admin can't create a login for a code that doesn't exist.
async function createDealerLogin(
  admin: ReturnType<typeof createClient>,
  { dealerCode, password }: { dealerCode?: unknown; password?: string }
) {
  const code = normalizeDealerCode(dealerCode);
  if (!code) return { ok: false as const, dealerCode: null, message: 'Dealer Code is required.' };

  const { data: dealer, error } = await admin
    .from('dealer_directory')
    .select('customer_code, customer_name, mobile_no')
    .eq('customer_code', code)
    .maybeSingle();
  if (error) return { ok: false as const, dealerCode: code, message: error.message };
  if (!dealer) return { ok: false as const, dealerCode: code, message: `Dealer Code ${code} not found in the Dealer Directory.` };

  const result = await createLogin(admin, {
    role: 'DEALER',
    name: dealer.customer_name,
    email: dealerLoginEmail(code),
    mobile: dealer.mobile_no,
    // Default Dealer password is its own code followed by @123, e.g. C30001@123.
    password: password || `${code}@123`,
    dealerCode: code,
  });
  return result.ok
    ? { ...result, dealerCode: code, name: dealer.customer_name }
    : { ...result, dealerCode: code };
}

// An Employee login from one row of the uploaded HR sheet: an ADMIN with
// every Admin Console feature. The Admin Console never offers creating
// Dealer logins or Users (both SUPERADMIN-only below), so that is all an
// Employee can't do.
async function createEmployeeLogin(
  admin: ReturnType<typeof createClient>,
  { employeeId, name, email, branchId, reportingManager }:
    { employeeId?: unknown; name?: unknown; email?: unknown; branchId?: number | null; reportingManager?: unknown }
) {
  const id = normalizeEmployeeId(employeeId);
  const fullName = String(name ?? '').trim();
  const workEmail = String(email ?? '').trim().toLowerCase();
  if (!id) return { ok: false as const, employeeId: null, message: 'Employee ID is required.' };
  if (!EMPLOYEE_ID_PATTERN.test(id)) {
    return { ok: false as const, employeeId: id, message: 'Employee ID can only have letters, numbers, dot, dash or underscore.' };
  }
  if (!fullName) return { ok: false as const, employeeId: id, message: 'Full Name is required.' };

  const result = await createLogin(admin, {
    role: 'ADMIN',
    name: fullName,
    email: employeeLoginEmail(id),
    profileEmail: workEmail || null,
    password: EMPLOYEE_DEFAULT_PASSWORD,
    // No modules by default: a Super Admin grants them in Users. Complaints
    // access (filing, approving) is assigned separately and needs none of these.
    permissions: [],
    employeeId: id,
    branchId: branchId ?? null,
    reportingManager: String(reportingManager ?? '').trim() || null,
  });
  if (result.ok) {
    const { error: flagError } = await admin.auth.admin.updateUserById(result.id, { app_metadata: { must_change_password: true } });
    if (flagError) console.error('[manage-users] could not set must_change_password:', flagError.message);
  }
  return { ...result, employeeId: id };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS_HEADERS });

  const SUPABASE_URL = Deno.env.get('SUPABASE_URL');
  const SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) {
    return json({ message: 'Server is missing SUPABASE_URL/SUPABASE_SERVICE_ROLE_KEY.' }, 500);
  }
  const admin = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const token = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
  if (!token) return json({ message: 'Missing Authorization header.' }, 401);

  const { data: callerAuth, error: callerAuthError } = await admin.auth.getUser(token);
  if (callerAuthError || !callerAuth?.user) return json({ message: 'Invalid or expired session.' }, 401);

  const { data: callerProfile, error: callerProfileError } = await admin
    .from('profiles')
    .select('role, permissions')
    .eq('id', callerAuth.user.id)
    .single();
  if (callerProfileError || !callerProfile) return json({ message: 'Caller profile not found.' }, 403);

  let body: { action?: string; payload?: Record<string, unknown> };
  try {
    body = await req.json();
  } catch {
    return json({ message: 'Invalid JSON body.' }, 400);
  }
  const { action, payload = {} } = body;

  // Every action here defaults to SUPERADMIN-only (creating logins, granting
  // permissions, etc. -- the frontend route guard is UX only, this is the
  // real boundary). list_dealer_directory is the one exception: it's a
  // read-only lookup shown on the shared "Dealers" sidebar page (see
  // pages/Dealers/DealersDirectory.jsx) and in the Schemes "pick dealers"
  // step (pages/Schemes/CreateSchemeModal.jsx), so an ADMIN granted either
  // the `dealers` or the `schemes` permission can call it too.
  const isSuperAdmin = callerProfile.role === 'SUPERADMIN';
  const isDealerDirectoryRead =
    action === 'list_dealer_directory' &&
    callerProfile.role === 'ADMIN' &&
    Array.isArray(callerProfile.permissions) &&
    (callerProfile.permissions.includes('dealers') || callerProfile.permissions.includes('schemes'));
  // The Admin dashboard figures: each Admin gets only the figures for the
  // features they were granted (checked again inside the action).
  const isAdminDashboard = action === 'admin_dashboard' && callerProfile.role === 'ADMIN';
  // An Admin given the `users` feature can run the day-to-day Users actions.
  // They cannot delete logins, cannot give or take away the `users` feature,
  // and cannot touch a Super Admin (checked below). Those stay Super Admin only.
  const USERS_FEATURE_ACTIONS = [
    'list_users', 'list_branches', 'create_admin', 'create_dealer', 'bulk_create_dealers',
    'bulk_create_employees', 'set_password', 'update_permissions', 'update_status', 'update_user',
  ];
  const isUsersFeature =
    callerProfile.role === 'ADMIN' &&
    Array.isArray(callerProfile.permissions) &&
    callerProfile.permissions.includes('users') &&
    USERS_FEATURE_ACTIONS.includes(action || '');
  if (!isSuperAdmin && !isDealerDirectoryRead && !isAdminDashboard && !isUsersFeature) {
    return json({ message: 'You do not have permission to do this.' }, 403);
  }

  // For a caller who is not a Super Admin: refuse any action on a Super Admin login.
  if (!isSuperAdmin && isUsersFeature && typeof payload.userId === 'string') {
    const { data: target } = await admin.from('profiles').select('role').eq('id', payload.userId).maybeSingle();
    if (target?.role === 'SUPERADMIN') return json({ message: 'Only a Super Admin can change a Super Admin.' }, 403);
  }
  // Only a Super Admin gives or removes the `users` feature.
  const withoutUsersFeature = (list: unknown) => cleanPermissions(list).filter((p) => p !== 'users');

  try {
    switch (action) {
      case 'list_users': {
        const role = payload.role as string | undefined;
        // Employees are rows with an employee_id. `employees: true` lists only
        // them, `employees: false` only the other Admins. A Super Admin who is
        // also an employee is listed with the employees.
        const employees = payload.employees as boolean | undefined;
        // The API returns at most 1000 rows per request, so read page by page.
        // The id is the tie-break that keeps pages stable.
        const pageSize = 1000;
        const users: unknown[] = [];
        for (let from = 0; ; from += pageSize) {
          let query = admin
            .from('profiles')
            .select('id, email, name, mobile_number, selling_branch_id, role, status, permissions, dealer_code, employee_id, reporting_manager, created_at, department, sub_department, designation, grade, region, hr_branch, hr_sub_branch, date_of_joining, leaving_date, hr_status')
            .order('created_at', { ascending: false })
            .order('id')
            .range(from, from + pageSize - 1);
          if (role === 'ADMIN' && employees === true) query = query.in('role', ['ADMIN', 'SUPERADMIN']);
          else if (role) query = query.eq('role', role);
          if (employees === true) query = query.not('employee_id', 'is', null);
          if (employees === false) query = query.is('employee_id', null);
          const { data, error } = await query;
          if (error) throw error;
          users.push(...(data ?? []));
          if (!data || data.length < pageSize) break;
        }
        return json({ users });
      }

      case 'admin_dashboard': {
        const permissions: string[] = Array.isArray(callerProfile.permissions) ? callerProfile.permissions : [];
        const has = (key: string) => permissions.includes(key);
        const count = async (query: PromiseLike<{ count: number | null; error: { message: string } | null }>) => {
          const { count: n, error } = await query;
          if (error) throw new Error(error.message);
          return n ?? 0;
        };
        const head = { count: 'exact' as const, head: true };

        // Today and this month in Indian time.
        const ist = new Date(Date.now() + 5.5 * 3600000);
        const today = ist.toISOString().slice(0, 10);
        const monthStart = `${today.slice(0, 7)}-01`;
        const out: Record<string, unknown> = {};

        if (has('dealers')) {
          const [total, withLogin] = await Promise.all([
            count(admin.from('dealer_directory').select('customer_code', head)),
            count(admin.from('profiles').select('id', head).eq('role', 'DEALER')),
          ]);
          out.dealers = { total, withLogin, withoutLogin: Math.max(total - withLogin, 0) };
        }

        if (has('schemes')) {
          const [active, upcoming, total] = await Promise.all([
            count(admin.from('schemes').select('id', head).lte('start_date', today).gte('end_date', today)),
            count(admin.from('schemes').select('id', head).gt('start_date', today)),
            count(admin.from('schemes').select('id', head)),
          ]);
          out.schemes = { active, upcoming, total };
        }

        if (has('warranty')) {
          const [pending, issuedMonth, issued] = await Promise.all([
            count(admin.from('warranty_certificates').select('id', head).eq('status', 'PENDING')),
            count(admin.from('warranty_certificates').select('id', head).eq('status', 'ISSUED').gte('created_at', monthStart)),
            count(admin.from('warranty_certificates').select('id', head).eq('status', 'ISSUED')),
          ]);
          out.warranty = { pending, issuedMonth, issued };
        }

        if (has('queries')) {
          const [open, inProgress, resolvedMonth] = await Promise.all([
            count(admin.from('dealer_queries').select('id', head).eq('status', 'Open')),
            count(admin.from('dealer_queries').select('id', head).eq('status', 'In Progress')),
            count(admin.from('dealer_queries').select('id', head).in('status', ['Resolved', 'Closed']).gte('resolved_at', monthStart)),
          ]);
          out.queries = { open, inProgress, resolvedMonth };
        }

        if (has('dealerUnlocking')) {
          // The figures depend on the person's credit role. No credit role, no figures.
          const { data: employee } = await admin.from('employee_profile')
            .select('employee_id, role_id, is_active').eq('auth_user_id', callerAuth.user.id).maybeSingle();
          const { data: role } = employee?.is_active
            ? await admin.from('mst_role').select('role_name').eq('role_id', employee.role_id).maybeSingle()
            : { data: null };
          const openStatuses = ['pending', 'referred'];
          if (employee?.is_active && role?.role_name === 'Requester') {
            const [open, decided] = await Promise.all([
              count(admin.from('requisition').select('requisition_id', head).eq('requester_employee_id', employee.employee_id).in('status', openStatuses)),
              count(admin.from('requisition').select('requisition_id', head).eq('requester_employee_id', employee.employee_id).in('status', ['approved', 'rejected']).gte('updated_at', monthStart)),
            ]);
            out.credit = { role: 'Requester', open, decidedMonth: decided };
          } else if (employee?.is_active && role?.role_name === 'Approver') {
            // Waiting on this person: Temporary requests assigned to them, plus
            // Permanent requests where they sit at the request's current level.
            const { data: seats } = await admin.from('requisition_approver').select('requisition_id, level').eq('approver_employee_id', employee.employee_id);
            const seatIds = [...new Set((seats ?? []).map((x: { requisition_id: string }) => x.requisition_id))];
            const { data: heldOpen } = seatIds.length
              ? await admin.from('requisition').select('requisition_id, approval_stage').in('requisition_id', seatIds).in('status', openStatuses)
              : { data: [] };
            const permanentWaiting = (heldOpen ?? []).filter((r: { requisition_id: string; approval_stage: number }) =>
              (seats ?? []).some((x: { requisition_id: string; level: number }) => x.requisition_id === r.requisition_id && x.level === r.approval_stage)).length;
            const [temporaryWaiting, approved, forwarded, rejected] = await Promise.all([
              count(admin.from('requisition').select('requisition_id', head).eq('assigned_to_employee_id', employee.employee_id).in('status', openStatuses)
                .or('form_data->>requestType.is.null,form_data->>requestType.neq.Permanent')),
              count(admin.from('requisition_approval').select('requisition_id', head).eq('approved_by_employee_id', employee.employee_id).gte('approved_at', monthStart)),
              count(admin.from('requisition_first_approval').select('requisition_id', head).eq('approved_by_employee_id', employee.employee_id).gte('approved_at', monthStart)),
              count(admin.from('requisition_rejection').select('requisition_id', head).eq('rejected_by_employee_id', employee.employee_id).gte('rejected_at', monthStart)),
            ]);
            out.credit = { role: 'Approver', open: temporaryWaiting + permanentWaiting, decidedMonth: approved + forwarded + rejected };
          } else if (employee?.is_active && role?.role_name === 'EDP') {
            const [open, decided] = await Promise.all([
              count(admin.from('requisition').select('requisition_id', head).in('status', openStatuses)),
              count(admin.from('requisition').select('requisition_id', head).eq('status', 'approved').gte('updated_at', monthStart)),
            ]);
            out.credit = { role: 'EDP', open, decidedMonth: decided };
          }
        }

        return json({ figures: out });
      }

      case 'dealer_money_summary': {
        const { data, error } = await admin.rpc('dealer_money_summary');
        if (error) throw error;
        return json({ summary: data });
      }

      case 'list_branches': {
        const { data, error } = await admin.from('selling_branches').select('id, name').order('name');
        if (error) throw error;
        return json({ branches: data });
      }

      case 'create_admin': {
        const { name, email, mobile, branchId, password, permissions, employeeCode } = payload as Record<string, string>;
        if (!name || !email) return json({ message: 'Name and email are required.' }, 400);
        const employeeId = normalizeEmployeeId(employeeCode);
        if (!employeeId) return json({ message: 'Employee code is required.' }, 400);
        if (!EMPLOYEE_ID_PATTERN.test(employeeId)) {
          return json({ message: 'Employee code can only use letters, numbers, dot, dash and underscore.' }, 400);
        }
        const { data: codeTaken } = await admin.from('profiles').select('id').eq('employee_id', employeeId).maybeSingle();
        if (codeTaken) return json({ message: 'This employee code already has a login.' }, 400);
        if (!mobile || !branchId) return json({ message: 'Mobile number and branch are required.' }, 400);
        const branchNumber = Number(branchId);
        const { data: branchRow } = Number.isInteger(branchNumber)
          ? await admin.from('selling_branches').select('id').eq('id', branchNumber).maybeSingle()
          : { data: null };
        if (!branchRow) return json({ message: 'Select a valid branch.' }, 400);
        if (!/^\d{10}$/.test(String(mobile).trim())) return json({ message: 'Mobile number must be 10 digits.' }, 400);
        const result = await createLogin(admin, { role: 'ADMIN', name, email, mobile: String(mobile).trim(), branchId: branchNumber, password, permissions: isSuperAdmin ? permissions : withoutUsersFeature(permissions), employeeId });
        if (!result.ok) return json({ message: result.message }, 400);
        return json({ user: { id: result.id, email: result.email, name, role: 'ADMIN' } });
      }

      case 'create_dealer': {
        const { dealerCode, password } = payload as Record<string, string>;
        const result = await createDealerLogin(admin, { dealerCode, password });
        if (!result.ok) return json({ message: result.message }, 400);
        return json({ user: { id: result.id, dealerCode: result.dealerCode, name: result.name, role: 'DEALER' } });
      }

      case 'bulk_create_dealers': {
        const rows = Array.isArray(payload.dealers) ? (payload.dealers as Record<string, string>[]) : [];
        // Five at a time: each login hashes a password, so one by one is slow.
        const results = new Array(rows.length);
        let next = 0;
        await Promise.all(Array.from({ length: Math.min(5, rows.length) }, async () => {
          while (next < rows.length) {
            const index = next++;
            const result = await createDealerLogin(admin, { dealerCode: rows[index].dealerCode, password: rows[index].password });
            results[index] = result.ok
              ? { dealerCode: result.dealerCode, ok: true }
              : { dealerCode: result.dealerCode, ok: false, message: result.message };
          }
        }));
        return json({ results });
      }

      case 'bulk_create_employees': {
        const rows = Array.isArray(payload.employees) ? (payload.employees as Record<string, string>[]) : [];
        // Skip IDs that already have a login, so the same sheet can be
        // uploaded again after HR adds new rows.
        const ids = rows.map((r) => normalizeEmployeeId(r.employeeId)).filter(Boolean);
        const { data: existing, error: existingError } = await admin
          .from('profiles')
          .select('employee_id')
          .in('employee_id', ids.length ? ids : ['']);
        if (existingError) throw existingError;
        const existingIds = new Set((existing || []).map((r) => r.employee_id));

        // The sheet's Branch column arrives as a branch id. Ignore ids that
        // are not real branches rather than failing the row.
        const { data: branchRows, error: branchError } = await admin.from('selling_branches').select('id');
        if (branchError) throw branchError;
        const validBranchIds = new Set((branchRows || []).map((b) => Number(b.id)));
        const branchFor = (row: Record<string, string>) => {
          const n = Number(row.branchId);
          return row.branchId !== '' && row.branchId != null && validBranchIds.has(n) ? n : null;
        };

        const results = [];
        for (const row of rows) {
          const id = normalizeEmployeeId(row.employeeId);
          const branchId = branchFor(row);
          if (existingIds.has(id)) {
            // Re-uploading the sheet fills in the branch and reporting manager
            // of an Employee who already has a login. Nothing else about them
            // is changed, and an empty cell never clears a saved value.
            const manager = String(row.reportingManager ?? '').trim();
            const fill: Record<string, unknown> = {};
            if (branchId !== null) fill.selling_branch_id = branchId;
            if (manager) fill.reporting_manager = manager;
            if (Object.keys(fill).length > 0) {
              const { error: fillError } = await admin.from('profiles').update(fill).eq('employee_id', id);
              if (fillError) {
                results.push({ employeeId: id, ok: false, message: fillError.message });
                continue;
              }
            }
            results.push({ employeeId: id, ok: false, skipped: true, message: 'Login already exists.' });
            continue;
          }
          const result = await createEmployeeLogin(admin, { ...row, branchId });
          results.push(
            result.ok
              ? { employeeId: result.employeeId, ok: true }
              : { employeeId: result.employeeId, ok: false, message: result.message }
          );
        }
        return json({ results });
      }

      case 'set_password': {
        const { userId, password } = payload as { userId?: string; password?: string };
        if (!userId) return json({ message: 'userId is required.' }, 400);
        if (!password || password.length < 6) return json({ message: 'Password must be at least 6 characters.' }, 400);
        const { error } = await admin.auth.admin.updateUserById(userId, { password });
        if (error) return json({ message: error.message }, 400);
        return json({ ok: true });
      }

      case 'list_dealer_directory': {
        // Reference data synced from the separate "DUROPLY APP LAUNCHER"
        // project's customer_master table (see
        // supabase/scripts/importDealerDirectory.js) -- not logins, just
        // what a Super Admin browses before deciding who to actually create
        // a Dealer login for via create_dealer/bulk_create_dealers above.
        // PostgREST caps a single response at max_rows (1000 -- see
        // supabase/config.toml), well under this table's ~1,900 rows, so
        // this has to page through it rather than doing one .select().
        const directoryRows = [];
        const PAGE_SIZE = 1000;
        for (let from = 0; ; from += PAGE_SIZE) {
          const { data, error } = await admin
            .from('dealer_directory')
            .select('customer_code, customer_name, email, mobile_no, zone, selling_branch, market_name, credit_limit, synced_at')
            .order('customer_name', { ascending: true })
            .range(from, from + PAGE_SIZE - 1);
          if (error) throw error;
          directoryRows.push(...data);
          if (data.length < PAGE_SIZE) break;
        }
        return json({ dealers: directoryRows });
      }

      case 'update_permissions': {
        const { userId, permissions } = payload as { userId?: string; permissions?: unknown };
        if (!userId) return json({ message: 'userId is required.' }, 400);
        let next = cleanPermissions(permissions);
        if (!isSuperAdmin) {
          // Keep the person's `users` feature exactly as it is.
          const { data: current } = await admin.from('profiles').select('permissions').eq('id', userId).maybeSingle();
          const had = Array.isArray(current?.permissions) && current.permissions.includes('users');
          next = withoutUsersFeature(permissions);
          if (had) next.push('users');
        }
        const { error } = await admin
          .from('profiles')
          .update({ permissions: next })
          .eq('id', userId)
          .eq('role', 'ADMIN');
        if (error) throw error;
        return json({ ok: true });
      }

      case 'update_status': {
        const { userId, status } = payload as { userId?: string; status?: string };
        if (!userId || !['ACTIVE', 'INACTIVE'].includes(status || '')) {
          return json({ message: 'Invalid userId/status.' }, 400);
        }
        const { error } = await admin.from('profiles').update({ status }).eq('id', userId);
        if (error) throw error;
        return json({ ok: true });
      }

      // Edits the details of an Employee or Admin login (not Dealers or Super
      // Admins). The sign-in address follows the details: an Employee ID login
      // is `<id>@employees...`, so changing the Employee ID changes it too; an
      // email login follows the work email. The password is never touched.
      case 'update_user': {
        const { userId, name, email, mobile, employeeId, branchId, reportingManager } = payload as Record<string, unknown>;
        if (!userId) return json({ message: 'userId is required.' }, 400);

        const { data: target } = await admin.from('profiles').select('id, email, role, employee_id').eq('id', userId).maybeSingle();
        if (!target) return json({ message: 'This user was not found.' }, 404);
        if (target.role !== 'ADMIN') return json({ message: 'Only Employee and Admin logins can be edited here.' }, 400);

        const newName = String(name ?? '').trim();
        const newEmail = String(email ?? '').trim().toLowerCase();
        const newMobile = String(mobile ?? '').trim();
        if (!newName) return json({ message: 'Name is required.' }, 400);
        if (!/^\S+@\S+\.\S+$/.test(newEmail)) return json({ message: 'Enter a valid email address.' }, 400);
        if (newMobile && !/^\d{10}$/.test(newMobile)) return json({ message: 'Mobile number must be 10 digits.' }, 400);

        let newEmployeeId: string | null = target.employee_id;
        if (employeeId !== undefined) {
          newEmployeeId = normalizeEmployeeId(employeeId) || null;
          if (newEmployeeId && !EMPLOYEE_ID_PATTERN.test(newEmployeeId)) {
            return json({ message: 'Employee code can only use letters, numbers, dot, dash and underscore.' }, 400);
          }
        }

        let newBranchId: number | null = null;
        if (branchId !== undefined && branchId !== null && String(branchId) !== '') {
          newBranchId = Number(branchId);
          const { data: branchRow } = Number.isInteger(newBranchId)
            ? await admin.from('selling_branches').select('id').eq('id', newBranchId).maybeSingle()
            : { data: null };
          if (!branchRow) return json({ message: 'Select a valid branch.' }, 400);
        }

        // Which address does this person sign in with, and does it change?
        const { data: authData, error: authLookupError } = await admin.auth.admin.getUserById(String(userId));
        if (authLookupError || !authData?.user?.email) return json({ message: 'The login for this user was not found.' }, 404);
        const authEmail = authData.user.email.toLowerCase();
        const isIdLogin = authEmail.endsWith(`@${EMPLOYEE_LOGIN_DOMAIN}`);
        let newAuthEmail = authEmail;
        if (isIdLogin) {
          if (!newEmployeeId) {
            return json({ message: 'This person signs in with their Employee ID, so the Employee ID cannot be empty.' }, 400);
          }
          newAuthEmail = employeeLoginEmail(newEmployeeId);
        } else if (authEmail === String(target.email).toLowerCase()) {
          newAuthEmail = newEmail;
        }

        // Email and Employee ID must stay unique across logins.
        const { data: emailHolder } = await admin.from('profiles').select('name').eq('email', newEmail).neq('id', userId).maybeSingle();
        if (emailHolder) return json({ message: `${newEmail} is already used by ${emailHolder.name}.` }, 400);
        if (newEmployeeId) {
          const { data: codeHolder } = await admin.from('profiles').select('name').eq('employee_id', newEmployeeId).neq('id', userId).maybeSingle();
          if (codeHolder) return json({ message: `Employee code ${newEmployeeId} is already used by ${codeHolder.name}.` }, 400);
        }

        if (newAuthEmail !== authEmail) {
          const { error: authUpdateError } = await admin.auth.admin.updateUserById(String(userId), { email: newAuthEmail, email_confirm: true });
          if (authUpdateError) return json({ message: authUpdateError.message }, 400);
        }
        const { error: updateError } = await admin
          .from('profiles')
          .update({
            name: newName,
            email: newEmail,
            mobile_number: newMobile || null,
            employee_id: newEmployeeId,
            selling_branch_id: newBranchId,
            // Not sent (Admins tab) leaves it alone; sent empty clears it.
            ...(reportingManager !== undefined ? { reporting_manager: String(reportingManager).trim() || null } : {}),
          })
          .eq('id', userId);
        if (updateError) {
          // Put the sign-in address back, so the login and the details never disagree.
          if (newAuthEmail !== authEmail) await admin.auth.admin.updateUserById(String(userId), { email: authEmail, email_confirm: true });
          throw updateError;
        }
        return json({ ok: true, loginEmail: newAuthEmail, loginChanged: newAuthEmail !== authEmail });
      }

      // Deletes an Employee or Admin login for good (the profile goes with it).
      // Refused for yourself, for Super Admins and Dealers, and for anyone set
      // up in Dealer Unlocking, because deleting the login would also delete
      // that credit setup (employee_profile cascades from profiles).
      case 'delete_user': {
        if (!isSuperAdmin) return json({ message: 'Only a Super Admin can delete a login.' }, 403);
        const { userId } = payload as { userId?: string };
        if (!userId) return json({ message: 'userId is required.' }, 400);
        if (userId === callerAuth.user.id) return json({ message: 'You cannot delete your own login.' }, 400);

        const { data: target } = await admin.from('profiles').select('id, role, name').eq('id', userId).maybeSingle();
        if (!target) return json({ message: 'This user was not found.' }, 404);
        if (target.role !== 'ADMIN') return json({ message: 'Only Employee and Admin logins can be deleted here.' }, 400);

        // Someone still active in Dealer Unlocking must be revoked there first
        // (Dealer Unlocking > Credit Users > Revoke). A revoked person keeps an
        // inactive employee_profile row, which is fine unless it has history.
        const { data: inCredit } = await admin.from('employee_profile').select('employee_id, is_active').eq('auth_user_id', userId).limit(1);
        if (inCredit && inCredit.length > 0 && inCredit[0].is_active) {
          return json({
            message: `${target.name} is still active in Dealer Unlocking. Open Dealer Unlocking > Credit Users, click Revoke on their row, then delete the login here.`,
          }, 400);
        }

        // Requests, approvals and routing rules point at a credit employee, and
        // the database refuses to remove a person who has any of them.
        const { error: deleteError } = await admin.auth.admin.deleteUser(userId);
        if (deleteError) {
          if (inCredit && inCredit.length > 0) {
            return json({
              message: `${target.name} has credit approval history (requests or approvals), so the login cannot be deleted. Use Deactivate instead. Their past records stay on file.`,
            }, 400);
          }
          throw deleteError;
        }
        return json({ ok: true });
      }

      default:
        return json({ message: `Unknown action: ${action}` }, 400);
    }
  } catch (err) {
    return json({ message: err instanceof Error ? err.message : 'Unexpected error.' }, 500);
  }
});
