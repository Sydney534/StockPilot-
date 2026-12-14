import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function getServiceKey(): string | null {
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (raw) {
    try {
      const keys = JSON.parse(raw);
      if (typeof keys.default === "string") return keys.default;
      const first = Object.values(keys).find(value => typeof value === "string");
      if (typeof first === "string") return first;
    } catch {
      // Fall through to standard Supabase Edge Function environment variables.
    }
  }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ||
    Deno.env.get("SUPABASE_SECRET_KEY") ||
    null;
}

function toHex(bytes: ArrayBuffer): string {
  return Array.from(new Uint8Array(bytes), b => b.toString(16).padStart(2, "0")).join("");
}

async function hmacSha512(secret: string, message: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-512" },
    false,
    ["sign"],
  );
  return toHex(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(message)));
}

function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function verifySignature(req: Request, rawBody: string): Promise<boolean> {
  const signingSecret = Deno.env.get("PAYSTACK_WEBHOOK_SECRET");
  const modernHeader = req.headers.get("Paystack-Signature");

  if (modernHeader && signingSecret) {
    const parts = modernHeader.split(",");
    const timestamp = parts.find(p => p.trim().startsWith("t="))?.trim().slice(2);
    const signatures = parts
      .filter(p => p.trim().startsWith("v1="))
      .map(p => p.trim().slice(3).split(":").at(-1) || "");

    const seconds = Number(timestamp);
    if (!Number.isFinite(seconds) || Math.abs(Date.now() / 1000 - seconds) > 300) return false;

    const expected = await hmacSha512(signingSecret, `${timestamp}.${rawBody}`);
    return signatures.some(signature => safeEqual(signature.toLowerCase(), expected));
  }

  const legacyHeader = req.headers.get("x-paystack-signature");
  const apiSecret = Deno.env.get("PAYSTACK_SECRET_KEY");
  if (legacyHeader && apiSecret && /^sk_(test|live)_/.test(apiSecret)) {
    const expected = await hmacSha512(apiSecret, rawBody);
    return /^[0-9a-f]{128}$/i.test(legacyHeader) && safeEqual(legacyHeader.toLowerCase(), expected);
  }
  return false;
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const rawBody = await req.text();
  if (!await verifySignature(req, rawBody)) {
    return json({ error: "Invalid Paystack signature." }, 401);
  }

  let event: any;
  try {
    event = JSON.parse(rawBody);
  } catch {
    return json({ error: "Invalid webhook payload." }, 400);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = getServiceKey();
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");
  if (!supabaseUrl || !serviceKey || !paystackSecret || !/^sk_(test|live)_/.test(paystackSecret)) {
    return json({ error: "Webhook service is not configured." }, 503);
  }

  const reference = String(event.data?.reference || "");
  if (!reference) return json({ error: "Missing payment reference." }, 400);

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  if (event.event === "charge.failed") {
    const { error } = await admin.from("payment_transactions")
      .update({ status: "failed" })
      .eq("reference", reference)
      .eq("status", "pending");
    if (error) {
      console.error("Could not mark failed payment:", error.message);
      return json({ error: "Could not update failed payment." }, 500);
    }
    return json({ received: true, failed: true });
  }

  if (event.event !== "charge.success") {
    return json({ received: true, ignored: true });
  }

  const { data: payment, error: paymentError } = await admin
    .from("payment_transactions")
    .select("user_id, plan_key, customer_email, amount_kobo, currency, status")
    .eq("reference", reference)
    .maybeSingle();

  if (paymentError || !payment) {
    console.error("Payment reference not found:", reference);
    return json({ error: "Payment reference not found." }, 404);
  }
  if (payment.status === "success") return json({ received: true, already_processed: true });
  if (payment.status !== "pending") return json({ received: true, ignored: true });

  const verificationResponse = await fetch(
    `https://api.paystack.co/transaction/verify/${encodeURIComponent(reference)}`,
    { headers: { Authorization: `Bearer ${paystackSecret}` } },
  );
  const verification = await verificationResponse.json().catch(() => null);
  const transaction = verification?.data;
  const metadata = transaction?.metadata || {};
  const valid =
    verificationResponse.ok &&
    verification?.status === true &&
    transaction?.status === "success" &&
    Number(transaction?.amount) === Number(payment.amount_kobo) &&
    transaction?.currency === payment.currency &&
    transaction?.reference === reference &&
    String(transaction?.customer?.email || "").toLowerCase() === payment.customer_email.toLowerCase() &&
    metadata.stockpilot_user_id === payment.user_id &&
    metadata.stockpilot_plan_key === payment.plan_key &&
    metadata.stockpilot_reference === reference;

  if (!valid) {
    console.error("Paystack transaction verification did not match the pending payment:", reference);
    return json({ error: "Payment verification failed." }, 400);
  }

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

  return json({ received: true, activated: true });
});
