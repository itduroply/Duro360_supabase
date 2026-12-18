import { createClient } from "npm:@supabase/supabase-js@2";

const trimSlash = (origin: string) => (origin.endsWith("/") ? origin.slice(0, -1) : origin);
const CONFIGURED_ORIGINS = (Deno.env.get("APP_ORIGIN") ?? "")
  .split(",").map((o) => trimSlash(o.trim())).filter(Boolean);
const ALLOWED_ORIGINS = ["http://localhost:5173", "http://localhost:5174", "http://localhost:5175", ...CONFIGURED_ORIGINS];
const BASE_HEADERS = {
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
  "Access-Control-Max-Age": "86400",
  Vary: "Origin",
  "Content-Type": "application/json",
};
function getCorsHeaders(request?: Request) {
  const origin = request?.headers.get("origin") ?? "";
  const allowOrigin = CONFIGURED_ORIGINS.length === 0
    ? "*"
    : ALLOWED_ORIGINS.includes(origin) ? origin : CONFIGURED_ORIGINS[0];
  return { ...BASE_HEADERS, "Access-Control-Allow-Origin": allowOrigin };
}
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: BASE_HEADERS });
function adminClient() {
  return createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
}
async function authenticatedUser(request: Request) {
  const token = request.headers.get("Authorization")?.replace("Bearer ", "");
  if (!token) return null;
  const { data, error } = await adminClient().auth.getUser(token);
  if (error) return null;
  return data.user;
}

const EMPLOYEE_ROLES = ["ADMIN", "SUPERADMIN"];
const DENIED = "You do not have access to DuroShop. Please contact the IT team.";

async function handle(request: Request): Promise<Response> {
  if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const shopUrl = Deno.env.get("DUROSHOP_SUPABASE_URL");
  const shopKey = Deno.env.get("DUROSHOP_SERVICE_ROLE_KEY");
  const appUrl = (Deno.env.get("DUROSHOP_APP_URL") ?? "https://duroshop-app.vercel.app").replace(/\/+$/, "");
  if (!shopUrl || !shopKey) {
    console.error("[duroshop-sso] DUROSHOP_SUPABASE_URL or DUROSHOP_SERVICE_ROLE_KEY is not set.");
    return json({ error: "DuroShop login is not set up yet. Please contact the IT team." }, 500);
  }

  const caller = await authenticatedUser(request);
  if (!caller) return json({ error: "Please sign in to Duro360 again." }, 401);

  const { data: profile } = await adminClient().from("profiles")
    .select("email, role, status, permissions").eq("id", caller.id).maybeSingle();
  if (!profile || profile.status !== "ACTIVE" || !EMPLOYEE_ROLES.includes(profile.role)) {
    return json({ error: DENIED }, 403);
  }
  // DuroShop is assigned in Users: the Super Admin always has it, others only once given 'duroshop'.
  const permissions = Array.isArray(profile.permissions) ? profile.permissions : [];
  if (profile.role !== "SUPERADMIN" && !permissions.includes("duroshop")) {
    return json({ error: DENIED }, 403);
  }
  const email = String(profile.email ?? "").trim().toLowerCase();
  if (!email) return json({ error: "No work email is saved on your profile. Please contact the IT team." }, 400);

  const shop = createClient(shopUrl, shopKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: `Bearer ${shopKey}` } },
  });

  const { data: verdict, error: checkError } = await shop.rpc("auth_check_email", { p_email: email, p_as_admin: false });
  if (checkError) {
    console.error("[duroshop-sso] auth_check_email failed:", checkError.message);
    return json({ error: `We could not reach DuroShop. Please try again. (${checkError.message})` }, 502);
  }
  if (verdict !== "ok") return json({ error: DENIED }, 403);

  // NEW: first-time DuroShop user. Make sure a confirmed Auth user exists before generateLink,
  // so generateLink always returns a 'magiclink' token (not 'signup'), which /sso verifies.
  const { error: createError } = await shop.auth.admin.createUser({ email, email_confirm: true });
  if (createError) {
    const alreadyThere = createError.code === "email_exists" ||
      /already (been )?registered/i.test(createError.message ?? "");
    if (!alreadyThere) {
      console.error("[duroshop-sso] could not create the DuroShop user:", createError.message);
      return json({ error: "We could not sign you in to DuroShop. Please try again." }, 500);
    }
  }

  const { data: link, error: linkError } = await shop.auth.admin.generateLink({ type: "magiclink", email });
  const tokenHash = link?.properties?.hashed_token;
  if (linkError || !tokenHash) {
    console.error("[duroshop-sso] could not make the sign-in link:", linkError?.message);
    return json({ error: `We could not sign you in to DuroShop. Please try again. (${linkError?.message ?? "no token"})` }, 500);
  }

  return json({ url: `${appUrl}/sso#token_hash=${encodeURIComponent(tokenHash)}` });
}

Deno.serve(async (request) => {
  const cors = getCorsHeaders(request);
  if (request.method === "OPTIONS") return new Response("ok", { headers: cors });
  let response: Response;
  try {
    response = await handle(request);
  } catch (error) {
    console.error(error);
    response = json({ error: "Unexpected server error." }, 500);
  }
  const headers = new Headers(response.headers);
  for (const [key, value] of Object.entries(cors)) headers.set(key, value);
  return new Response(response.body, { status: response.status, headers });
});