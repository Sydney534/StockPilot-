# StockPilot Paystack test checkout setup

This release is intentionally restricted to Paystack **test mode**. The Edge Functions reject a live secret key.

## Required Supabase Edge Function secrets

Add these in the Supabase Dashboard under **Edge Functions → Secrets**. Enter the values directly in Supabase; never commit them to GitHub or paste them into chat.

- `PAYSTACK_SECRET_KEY`: the Paystack test secret key (`sk_test_...`).
- `PAYSTACK_WEBHOOK_SECRET`: the test-mode webhook signing secret (`whsec_...`) generated in Paystack's API configuration.
- `STOCKPILOT_APP_URL`: the deployed StockPilot site origin, for example `https://your-site.netlify.app` (no trailing path).

Supabase provides its own project URL and secret/publishable keys to Edge Functions.

## Functions

Deploy these functions after merging the code:

- `paystack-checkout` — authenticated checkout initialization; JWT verification enabled.
- `paystack-verify` — authenticated return-page verification; JWT verification enabled.
- `paystack-webhook` — Paystack event receiver; platform JWT verification disabled because Paystack signs requests itself. The function verifies the Paystack signature before processing any event.

The webhook endpoint for this Supabase project is:

`https://sujhxrprtbjiojksjlfn.supabase.co/functions/v1/paystack-webhook`

Register that URL as the **test-mode webhook URL** in Paystack. Configure a webhook signing secret for test mode and store the matching value in `PAYSTACK_WEBHOOK_SECRET`.

## Database

Apply migration `202612120005_paystack_test_checkout.sql` after merging. It creates a private payment ledger (no browser-role access) and a service-role-only database function that atomically marks a verified payment successful and activates the matching user's plan.

## Current billing behavior

A successful payment activates the selected plan for one month. This first release uses a one-time checkout and **manual renewal**; automatic recurring charges are not enabled. The server controls the plan price:

- Basic: NGN 5,000
- Business: NGN 10,000
- Professional: NGN 18,000

The webhook and return verification both ask Paystack to verify the transaction server-side and compare the amount, currency, reference, customer email, and StockPilot metadata before granting access.

Do not switch to live credentials or accept real customer payments as part of this test-mode release.
