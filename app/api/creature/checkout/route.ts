import { NextRequest, NextResponse } from "next/server";
import { supabaseAdmin } from "@/lib/supabaseAdmin";
import { stripeServer } from "@/lib/stripeServer";

// Starts a Same Heart Creature subscription -- same trust model as
// app/api/sponsor/checkout/route.ts: the client only ever sends which
// plan it wants, never a price. The real Stripe price id is read fresh
// from creature_plans.stripe_price_id (set directly in Supabase once
// the matching recurring Price exists in the Stripe Dashboard -- see
// the comment above the creature_plans insert in supabase/schema.sql).
//
// Unlike the sponsor flow, this needs the signed-in person's id up
// front (a subscription belongs to an account, not a one-off form), so
// this route requires the same Bearer token every other creature route
// uses.
const SITE_URL = "https://sameheart.ca";

export async function POST(request: NextRequest) {
  const authHeader = request.headers.get("authorization");
  const token = authHeader?.startsWith("Bearer ") ? authHeader.slice(7) : null;
  if (!token) {
    return NextResponse.json({ error: "Sign in first." }, { status: 401 });
  }

  const admin = supabaseAdmin();
  const { data: userData, error: userError } = await admin.auth.getUser(token);
  if (userError || !userData.user) {
    return NextResponse.json({ error: "Your session's expired -- sign in again." }, { status: 401 });
  }
  const profileId = userData.user.id;
  const email = userData.user.email ?? undefined;

  let planKey: string;
  try {
    const body = await request.json();
    planKey = String(body.planKey || "");
  } catch {
    return NextResponse.json({ error: "Couldn't read that request." }, { status: 400 });
  }
  if (!planKey) {
    return NextResponse.json({ error: "Missing plan." }, { status: 400 });
  }

  const { data: plan, error: planError } = await admin
    .from("creature_plans")
    .select("key, name, stripe_price_id")
    .eq("key", planKey)
    .eq("active", true)
    .maybeSingle();
  if (planError || !plan) {
    return NextResponse.json({ error: "That plan doesn't exist." }, { status: 400 });
  }
  if (!plan.stripe_price_id) {
    return NextResponse.json(
      { error: "This plan isn't ready for checkout yet -- ask the site owner to finish setting it up in Stripe." },
      { status: 503 }
    );
  }

  try {
    const stripe = stripeServer();
    const session = await stripe.checkout.sessions.create({
      mode: "subscription",
      payment_method_types: ["card"],
      customer_email: email,
      line_items: [{ price: plan.stripe_price_id, quantity: 1 }],
      metadata: { profile_id: profileId, plan_key: plan.key },
      subscription_data: { metadata: { profile_id: profileId, plan_key: plan.key } },
      success_url: `${SITE_URL}/companion?checkout=success`,
      cancel_url: `${SITE_URL}/companion?checkout=cancelled`,
    });

    if (!session.url) {
      return NextResponse.json({ error: "Couldn't start checkout -- try again." }, { status: 503 });
    }
    return NextResponse.json({ url: session.url });
  } catch (err) {
    console.error("Creature checkout session failed:", err);
    return NextResponse.json(
      { error: "Companion checkout isn't switched on yet -- ask the site owner to finish its setup." },
      { status: 503 }
    );
  }
}
