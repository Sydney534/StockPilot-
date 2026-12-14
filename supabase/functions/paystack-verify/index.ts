import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function readKey(raw: string | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed.startsWith("{")) return trimmed;
  try {
    const parsed = JSON.parse(trimmed);
    if (typeof parsed.default === "string") return parsed.default;
    const first = Object.values(parsed).find(value => typeof value === "string");
    return typeof first === "string" ? first : null;
  } catch {
    return null;
  }
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function getServiceKey(): string | null {
  return readKey(Deno.env.get("SUPABASE_SECRET_KEYS")) ||
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ||
    Deno.env.get("SUPABASE_SECRET_KEY") ||
    null;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const token = req.headers.get("Authorization")?.replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Sign in to verify this payment." }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableRaw = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ||
    Deno.env.get("SUPABASE_ANON_KEY") ||
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const serviceKey = getServiceKey();
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");

  if (!supabaseUrl || !publishableRaw || !serviceKey || !paystackSecret || !/^sk_(test|live)_/.test(paystackSecret)) {
    return json({ error: "Payment verification is not configured." }, 503);
  }

  const publishableKey = readKey(publishableRaw);
  if (!publishableKey) {
    return json({ error: "Supabase publishable key configuration is invalid." }, 503);
  }

  const userClient = createClient(supabaseUrl, publishableKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userResult, error: userError } = await userClient.auth.getUser(token);
  if (userError || !userResult.user) return json({ error: "Your session has expired." }, 401);

  let body: { reference?: string };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid verification request." }, 400);
  }
  const reference = String(body.reference || "");
  if (!/^sp-[a-f0-9]{32}$/i.test(reference)) {
    return json({ error: "Invalid payment reference." }, 400);
  }

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: payment, error: paymentError } = await admin
    .from("payment_transactions")
    .select("user_id, plan_key, customer_email, amount_kobo, currency, status")
    .eq("reference", reference)
    .eq("user_id", userResult.user.id)
    .maybeSingle();

  if (paymentError || !payment) return json({ error: "Payment record not found." }, 404);
  if (payment.status === "success") {
    return json({ verified: true, already_processed: true, plan_key: payment.plan_key });
  }
  if (payment.status !== "pending") return json({ error: "This payment is no longer pending." }, 409);

  const response = await fetch(
    `https://api.paystack.co/transaction/verify/${encodeURIComponent(reference)}`,
    { headers: { Authorization: `Bearer ${paystackSecret}` } },
  );
  const result = await response.json().catch(() => null);
  const transaction = result?.data;
  const metadata = transaction?.metadata || {};

  const valid =
    response.ok &&
    result?.status === true &&
    transaction?.status === "success" &&
    Number(transaction?.amount) === Number(payment.amount_kobo) &&
    transaction?.currency === payment.currency &&
    transaction?.reference === reference &&
    String(transaction?.customer?.email || "").toLowerCase() === payment.customer_email.toLowerCase() &&
    metadata.stockpilot_user_id === payment.user_id &&
    metadata.stockpilot_plan_key === payment.plan_key &&
    metadata.stockpilot_reference === reference;

  if (!valid) return json({ error: "Paystack has not confirmed this payment yet." }, 409);

  const paystackFeeKobo = Number.isSafeInteger(Number(transaction?.fees))
    ? Math.max(0, Number(transaction.fees))
    : 0;
  const { error: feeUpdateError } = await admin.from("payment_transactions")
    .update({ paystack_fee_kobo: paystackFeeKobo })
    .eq("reference", reference)
    .eq("status", "pending");

  if (feeUpdateError) {
    console.error("Could not save verified Paystack fee:", feeUpdateError.message);
    return json({ error: "Could not record payment processing fee." }, 500);
  }

  const { data: completed, error: completionError } = await admin.rpc(
    "complete_stockpilot_payment",
    {
      p_reference: reference,
      p_paystack_transaction_id: Number(transaction.id),
    },
  );

  if (completionError || completed !== true) {
    console.error("Could not activate subscription:", completionError?.message || "RPC returned false");
    return json({ error: "Payment was verified but subscription activation needs retry." }, 500);
  }

  return json({ verified: true, plan_key: payment.plan_key });
});
