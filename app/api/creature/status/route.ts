import { NextRequest, NextResponse } from "next/server";
import { supabaseAdmin } from "@/lib/supabaseAdmin";

// Read-only: what plan is this person actually on, and how much of
// this month's cap have they used. Same server-trust reasoning as the
// chat route -- the client never computes or claims any of this itself.
export async function GET(request: NextRequest) {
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

  const { data: subRow } = await admin
    .from("creature_subscriptions")
    .select("plan_key, status")
    .eq("profile_id", profileId)
    .maybeSingle();
  const planKey = subRow?.status === "active" ? subRow.plan_key : "free";

  const { data: plan, error: planError } = await admin
    .from("creature_plans")
    .select("key, name, monthly_message_cap")
    .eq("key", planKey)
    .maybeSingle();
  if (planError || !plan) {
    return NextResponse.json({ error: "Couldn't check your plan right now." }, { status: 503 });
  }

  const startOfMonth = new Date();
  startOfMonth.setUTCDate(1);
  startOfMonth.setUTCHours(0, 0, 0, 0);
  const { count: usedThisMonth } = await admin
    .from("creature_messages")
    .select("id", { count: "exact", head: true })
    .eq("profile_id", profileId)
    .gte("created_at", startOfMonth.toISOString());

  return NextResponse.json({
    plan_key: plan.key,
    plan_name: plan.name,
    monthly_message_cap: plan.monthly_message_cap,
    messages_used: usedThisMonth ?? 0,
    messages_remaining: Math.max(0, plan.monthly_message_cap - (usedThisMonth ?? 0)),
  });
}
