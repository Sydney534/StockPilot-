import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const PLAN_AMOUNTS_KOBO: Record<string, number> = {
  basic: 500000,
  business: 1000000,
  professional: 1800000,
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function getSecretKey(): string | null {
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (raw) {
    try {
      const keys = JSON.parse(raw);
      if (keys.default) return keys.default;
      const first = Object.values(keys)[0];
      if (typeof first === "string") return first;
    } catch {
      // Fall through to the legacy environment variable.
    }
  }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const authorization = req.headers.get("Authorization");
  const token = authorization?.replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Sign in before starting checkout." }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableKeys = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");
  const serviceKey = getSecretKey();

  if (!supabaseUrl || !publishableKeys || !serviceKey || !paystackSecret) {
    return json({ error: "Payment service is not configured yet." }, 503);
  }

  // This first release is deliberately locked to Paystack test credentials.
  if (!paystackSecret.startsWith("sk_test_")) {
    return json({ error: "This checkout build only accepts Paystack test credentials." }, 503);
  }

  let publishableKey: string;
  try {
    const parsed = JSON.parse(publishableKeys);
    publishableKey = parsed.default || Object.values(parsed)[0] as string;
  } catch {
    return json({ error: "Supabase publishable key configuration is invalid." }, 503);
  }
  if (!publishableKey) return json({ error: "Supabase publishable key is missing." }, 503);

  const userClient = createClient(supabaseUrl, publishableKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userResult, error: userError } = await userClient.auth.getUser(token);
  if (userError || !userResult.user?.email) {
    return json({ error: "Your session could not be verified. Please sign in again." }, 401);
  }

  let body: { plan_key?: string };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid checkout request." }, 400);
  }

  const planKey = String(body.plan_key || "").toLowerCase();
  const amount = PLAN_AMOUNTS_KOBO[planKey];
  if (!amount) return json({ error: "Choose a valid StockPilot plan." }, 400);

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const reference = "sp-" + crypto.randomUUID().replaceAll("-", "");
  const { error: insertError } = await admin.from("payment_transactions").insert({
    user_id: userResult.user.id,
    reference,
    plan_key: planKey,
    customer_email: userResult.user.email,
    amount_kobo: amount,
    currency: "NGN",
    status: "pending",
  });

  if (insertError) {
    console.error("Could not create payment record:", insertError.message);
    return json({ error: "Could not start checkout. Please try again." }, 500);
  }

  const paystackResponse = await fetch("https://api.paystack.co/transaction/initialize", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${paystackSecret}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      email: userResult.user.email,
      amount: String(amount),
      currency: "NGN",
      reference,
      metadata: {
        stockpilot_user_id: userResult.user.id,
        stockpilot_plan_key: planKey,
        stockpilot_reference: reference,
      },
      ...(Deno.env.get("STOCKPILOT_APP_URL")
        ? { callback_url: new URL("/dashboard.html", Deno.env.get("STOCKPILOT_APP_URL")!).toString() }
        : {}),
    }),
  });

  const result = await paystackResponse.json().catch(() => null);
  if (!paystackResponse.ok || !result?.status || !result?.data?.authorization_url) {
    await admin.from("payment_transactions")
      .update({ status: "failed" })
      .eq("reference", reference)
      .eq("status", "pending");
    console.error("Paystack initialization failed:", result?.message || paystackResponse.status);
    return json({ error: "Paystack could not initialize checkout. Please try again." }, 502);
  }

  return json({
    authorization_url: result.data.authorization_url,
    reference,
    plan_key: planKey,
    amount_kobo: amount,
  });
});
