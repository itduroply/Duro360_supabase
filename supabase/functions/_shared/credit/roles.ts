import type { adminClient } from "./auth.ts";

type Admin = ReturnType<typeof adminClient>;

export type CreditProfile = {
  employee_id: number;
  employee_name: string | null;
  is_active: boolean;
  roles: string[]; // active role names; the main role (role_id) first
};

// The caller's credit profile with ALL of their active roles: the main role
// (employee_profile.role_id) plus any extra roles (employee_profile.extra_role_ids).
// Returns null when there is no profile.
export async function creditProfile(admin: Admin, authUserId: string): Promise<CreditProfile | null> {
  const { data: profile } = await admin.from("employee_profile")
    .select("employee_id, employee_name, role_id, extra_role_ids, is_active")
    .eq("auth_user_id", authUserId).maybeSingle();
  if (!profile) return null;

  const ids = [profile.role_id, ...((profile.extra_role_ids as number[] | null) ?? [])].filter((id) => id != null);
  const { data: roleRows } = ids.length
    ? await admin.from("mst_role").select("role_id, role_name, is_active").in("role_id", ids)
    : { data: [] };
  const byId = new Map((roleRows ?? []).filter((r) => r.is_active).map((r) => [Number(r.role_id), r.role_name as string]));
  const roles = [...new Set(ids.map((id) => byId.get(Number(id))).filter((name): name is string => Boolean(name)))];

  return { employee_id: profile.employee_id, employee_name: profile.employee_name, is_active: profile.is_active, roles };
}

export const hasAnyRole = (profile: CreditProfile, names: string[]) => profile.roles.some((r) => names.includes(r));
