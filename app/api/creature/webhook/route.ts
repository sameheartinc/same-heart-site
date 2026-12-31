import { NextRequest, NextResponse } from "next/server";
import { supabaseAdmin } from "@/lib/supabaseAdmin";
import { stripeServer } from "@/lib/stripeServer";

// The only place a creature_subscriptions row is ever marked 'active'
// (or moved off it) -- Stripe calls this directly, with a signature
// verified against STRIPE_CREATURE_WEBHOOK_SECRET, so a subscription's
// status can never be set by anything the client sends. Register this
// as its OWN endpoint in the Stripe Dashboard -- Developers -> Webhooks
// -- at https://sameheart.ca/api/creature/webhook (a separate endpoint
// from the existing sponsor webhook, with its own signing secret),
// listening for: checkout.session.completed, customer.subscription.updated,
// customer.subscription.deleted.
//
// Idempotent by design: every handler here does an upsert/update keyed
// on profile_id, so a retried delivery of the same event just writes
// the same state again.
export async function POST(request: NextRequest) {
  const webhookSecret = process.env.STRIPE_CREATURE_WEBHOOK_SECRET;
  if (!webhookSecret) {
    console.error("Creature webhook: STRIPE_CREATURE_WEBHOOK_SECRET is not set.");
    return NextResponse.json({ error: "Not configured." }, { status: 503 });
  }

  const signature = request.headers.get("stripe-signature");
  if (!signature) {
    return NextResponse.json({ error: "Missing signature." }, { status: 400 });
  }

  const rawBody = await request.text();

  let event;
  try {
    event = stripeServer().webhooks.constructEvent(rawBody, signature, webhookSecret);
  } catch (err) {
    console.error("Creature webhook: signature verification failed:", err);
    return NextResponse.json({ error: "Invalid signature." }, { status: 400 });
  }

  const admin = supabaseAdmin();

  if (event.type === "checkout.session.completed") {
    const session = event.data.object as {
      mode?: string;
      customer?: string;
      subscription?: string;
      metadata?: { profile_id?: string; plan_key?: string };
    };
    if (session.mode === "subscription" && session.metadata?.profile_id && session.metadata?.plan_key) {
      const { error } = await admin.from("creature_subscriptions").upsert(
        {
          profile_id: session.metadata.profile_id,
          plan_key: session.metadata.plan_key,
          status: "active",
          stripe_customer_id: session.customer ?? null,
          stripe_subscription_id: session.subscription ?? null,
          updated_at: new Date().toISOString(),
        },
        { onConflict: "profile_id" }
      );
      if (error) console.error("Creature webhook: failed to upsert subscription:", error.message);
    }
  }

  if (event.type === "customer.subscription.updated" || event.type === "customer.subscription.deleted") {
    const sub = event.data.object as {
      id: string;
      status: string;
      current_period_end?: number;
      metadata?: { profile_id?: string; plan_key?: string };
    };
    const profileId = sub.metadata?.profile_id;
    if (profileId) {
      const status = event.type === "customer.subscription.deleted" ? "canceled" : sub.status;
      const { error } = await admin
        .from("creature_subscriptions")
        .update({
          status,
          current_period_end: sub.current_period_end ? new Date(sub.current_period_end * 1000).toISOString() : null,
          updated_at: new Date().toISOString(),
        })
        .eq("profile_id", profileId)
        .eq("stripe_subscription_id", sub.id);
      if (error) console.error("Creature webhook: failed to update subscription:", error.message);
    }
  }

  return NextResponse.json({ received: true });
}
