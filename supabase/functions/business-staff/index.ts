import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}
function readKey(raw: string | undefined): string | null {
  if (!raw) return null;
  const value = raw.trim();
  if (!value.startsWith("{")) return value;
  try {
    const parsed = JSON.parse(value);
    if (typeof parsed.default === "string") return parsed.default;
    const found = Object.values(parsed).find(v => typeof v === "string");
    return typeof found === "string" ? found : null;
  } catch { return null; }
}

const ROLE_PERMISSIONS: Record<string, Record<string, boolean>> = {
  manager: { products_view: true, products_manage: true, inventory_manage: true, sales_view: true, sales_manage: true, reports_view: true },
  sales: { products_view: true, products_manage: false, inventory_manage: false, sales_view: true, sales_manage: true, reports_view: true },
  inventory: { products_view: true, products_manage: false, inventory_manage: true, sales_view: false, sales_manage: false, reports_view: false },
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const token = req.headers.get("Authorization")?.replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Sign in before inviting staff." }, 401);

  const url = Deno.env.get("SUPABASE_URL");
  const publishable = readKey(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") || Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_PUBLISHABLE_KEY"));
  const secretRaw = Deno.env.get("SUPABASE_SECRET_KEYS") || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || Deno.env.get("SUPABASE_SECRET_KEY");
  const secret = readKey(secretRaw);
  if (!url || !publishable || !secret) return json({ error: "Staff invitations are not configured." }, 503);

  const userClient = createClient(url, publishable, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data: authData, error: authError } = await userClient.auth.getUser(token);
  const owner = authData.user;
  if (authError || !owner) return json({ error: "Your session could not be verified. Sign in again." }, 401);

  let body: { email?: string; role?: string; permissions?: Record<string, unknown> };
  try { body = await req.json(); } catch { return json({ error: "Invalid invitation request." }, 400); }
  const email = String(body.email || "").trim().toLowerCase();
  const role = String(body.role || "custom").toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return json({ error: "Enter a valid staff email address." }, 400);
  if (email === (owner.email || "").toLowerCase()) return json({ error: "You cannot invite your own account." }, 400);
  if (!["manager", "sales", "inventory", "custom"].includes(role)) return json({ error: "Choose a valid staff role." }, 400);

  const admin = createClient(url, secret, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data: staffMembership, error: staffMembershipError } = await admin
    .from("business_staff").select("id").eq("member_user_id", owner.id)
    .eq("status", "active").limit(1);
  if (staffMembershipError) return json({ error: "Could not verify business ownership." }, 500);
  if (staffMembership && staffMembership.length) {
    return json({ error: "Only the business owner can invite or manage staff accounts." }, 403);
  }

  const { data: subscription, error: subError } = await admin.from("account_subscriptions")
    .select("plan_key,subscription_status,trial_ends_at,current_period_ends_at,is_development_access")
    .eq("user_id", owner.id).maybeSingle();
  if (subError) return json({ error: "Could not verify the business plan." }, 500);
  const entitled = !!subscription && ["business", "professional"].includes(subscription.plan_key) && (
    subscription.is_development_access === true ||
    (subscription.subscription_status === "trialing" && subscription.trial_ends_at && new Date(subscription.trial_ends_at) > new Date()) ||
    (subscription.subscription_status === "active" && subscription.current_period_ends_at && new Date(subscription.current_period_ends_at) > new Date())
  );
  if (!entitled) return json({ error: "Staff accounts are available on Business and Professional plans." }, 403);

  const basicPermissions = ["products_view", "products_manage", "inventory_manage", "sales_view", "sales_manage", "reports_view"];
  const professionalPermissions = ["branches_view", "branches_manage", "suppliers_view", "suppliers_manage", "transfers_view", "transfers_manage", "analytics_view"];
  const supplied = body.permissions && typeof body.permissions === "object" ? body.permissions : ROLE_PERMISSIONS[role] || {};
  const permissions: Record<string, boolean> = {};
  for (const key of basicPermissions) permissions[key] = supplied[key] === true;
  for (const key of professionalPermissions) permissions[key] = subscription.plan_key === "professional" && supplied[key] === true;
  if (!permissions.products_view) return json({ error: "Staff must have permission to view products." }, 400);

  const { count, error: countError } = await admin.from("business_staff")
    .select("id", { count: "exact", head: true })
    .eq("owner_user_id", owner.id).in("status", ["pending", "active"]);
  if (countError) return json({ error: "Could not check your staff limit." }, 500);
  const staffLimit = subscription.plan_key === "professional" ? 10 : 3;
  if ((count || 0) >= staffLimit) return json({ error: `Your ${subscription.plan_key === "professional" ? "Professional" : "Business"} plan includes up to ${staffLimit} staff accounts. Remove an existing invitation or staff account first.` }, 409);

  const { data: duplicate, error: duplicateError } = await admin.from("business_staff")
    .select("id,status").eq("owner_user_id", owner.id).ilike("email", email).maybeSingle();
  if (duplicateError) return json({ error: "Could not check existing invitations." }, 500);
  if (duplicate && duplicate.status !== "revoked") return json({ error: "This email already has a pending invitation or staff account." }, 409);
  const wasPreviouslyStaff = !!duplicate && duplicate.status === "revoked";
  if (duplicate) await admin.from("business_staff").delete().eq("id", duplicate.id);

  // Invitations are only for people who already have a StockPilot account.
  // Search all auth-user pages so accounts beyond the first 1,000 are also found.
  let existingUser = null;
  for (let page = 1; page <= 20; page++) {
    const { data: userList, error: usersError } = await admin.auth.admin.listUsers({ page, perPage: 1000 });
    if (usersError) return json({ error: "Could not verify the invited email address." }, 500);
    existingUser = userList.users.find(u => (u.email || "").toLowerCase() === email) || null;
    if (existingUser || userList.users.length < 1000) break;
  }
  if (!existingUser) {
    return json({
      error: "This person does not have a StockPilot account yet. Ask them to register first, then invite the email address linked to their account."
    }, 404);
  }

  // Business and Professional subscribers are business owners, not eligible staff accounts.
  const { data: existingSubscription, error: existingBusinessError } = await admin
    .from("account_subscriptions").select("plan_key")
    .eq("user_id", existingUser.id).maybeSingle();
  if (existingBusinessError) return json({ error: "Could not check the invited account plan." }, 500);
  if (["business", "professional"].includes(String(existingSubscription?.plan_key || "").toLowerCase())) {
    return json({
      error: "This person has a Business or Professional account. Only Free or Basic account holders can join another business as staff."
    }, 409);
  }

  const { data: existingMemberships, error: membershipError } = await admin
    .from("business_staff").select("id")
    .eq("member_user_id", existingUser.id)
    .in("status", ["pending", "active"]).limit(1);
  if (membershipError) return json({ error: "Could not check existing staff access." }, 500);
  if (existingMemberships && existingMemberships.length) {
    return json({ error: "This person already has a pending or active staff invitation or membership." }, 409);
  }

  const memberUserId = existingUser.id;
  const { data: duplicate, error: duplicateError } = await admin.from("business_staff")
    .select("id,status").eq("owner_user_id", owner.id).ilike("email", email).maybeSingle();
  if (duplicateError) return json({ error: "Could not check existing invitations." }, 500);
  if (duplicate && duplicate.status !== "revoked") {
    return json({ error: "This email already has a pending invitation or staff account." }, 409);
  }
  if (duplicate) {
    const { error: deleteError } = await admin.from("business_staff").delete().eq("id", duplicate.id);
    if (deleteError) return json({ error: "Could not refresh the previous invitation. Please try again." }, 500);
  }

  const { error: insertError } = await admin.from("business_staff").insert({
    owner_user_id: owner.id,
    member_user_id: memberUserId,
    email,
    role,
    permissions,
    status: "pending",
  });
  if (insertError) {
    console.error("Staff membership insert failed:", insertError.message);
    return json({ error: "The invitation could not be saved. Please try again." }, 500);
  }

  return json({
    success: true,
    email,
    role,
    invite_sent: false,
    accept_url: "https://stockpilot-6nj.pages.dev/accept-invite.html",
    message: "Invitation created. The staff member must sign in with this StockPilot account and open https://stockpilot-6nj.pages.dev/accept-invite.html to review and accept the invitation.",
  });
});