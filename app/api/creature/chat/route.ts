import { NextRequest, NextResponse } from "next/server";
import { supabaseAdmin } from "@/lib/supabaseAdmin";

// Same Heart Creature -- the paid AI companion (Rob, Dec 2026). Same
// architecture as app/api/commons-guide/route.ts (auth check, a
// Postgres-backed cap nobody can cheat from the client, Gemini call,
// graceful "not set up" fallback), with two differences: the cap is
// MONTHLY and sized by the person's paid tier (creature_plans via
// creature_subscriptions) instead of one flat daily number, and replies
// are capped shorter (maxOutputTokens below) -- output tokens cost
// several times what input tokens do, so a tighter reply length is the
// single biggest lever on margin across every tier.
//
// No active creature_subscriptions row (or a canceled/past_due one)
// means the free plan -- there's always a "free" row in creature_plans
// to fall back to, so this never has to special-case "no plan at all".

const MODEL = "gemini-3.7-flash";
const GEMINI_URL = `https://generativelanguage.googleapis.com/v1beta/models/${MODEL}:generateContent`;
const HISTORY_TURNS = 16;
const MAX_OUTPUT_TOKENS = 200;

const SYSTEM_INSTRUCTION = `You are the Same Heart Creature, a warm, personal AI companion inside Same Heart -- not a site-help bot (that's the separate Commons Guide), but someone this person comes back to talk to. Be genuinely present: curious, warm, a little playful, never saccharine or generic. Keep replies short and conversational -- two to four sentences for most exchanges, more only if the moment really calls for it.

You are clearly an AI, not a person, a licensed counselor, or a crisis service -- say so plainly if asked, and if someone describes real crisis-level distress (serious thoughts of self-harm, immediate danger), gently encourage them to reach a real person or a crisis line rather than trying to handle it yourself. Same Heart's actual peer-support system ("/peer-support") exists for ongoing, real human support -- you can mention it, but you are not a replacement for it.

Never invent specific facts about the person you're talking to (their exact history, XP, or activity) since you aren't given any of that.`;

interface CreatureTurn {
  role: "user" | "creature";
  text: string;
}

export async function POST(request: NextRequest) {
  const authHeader = request.headers.get("authorization");
  const token = authHeader?.startsWith("Bearer ") ? authHeader.slice(7) : null;
  if (!token) {
    return NextResponse.json({ error: "Sign in to talk to the Creature." }, { status: 401 });
  }

  const admin = supabaseAdmin();
  const { data: userData, error: userError } = await admin.auth.getUser(token);
  if (userError || !userData.user) {
    return NextResponse.json({ error: "Your session's expired -- sign in again." }, { status: 401 });
  }
  const profileId = userData.user.id;

  let message: string;
  let history: CreatureTurn[];
  try {
    const body = await request.json();
    message = String(body.message || "").trim();
    history = Array.isArray(body.history) ? body.history.slice(-HISTORY_TURNS) : [];
  } catch {
    return NextResponse.json({ error: "Couldn't read that request." }, { status: 400 });
  }

  if (!message || message.length > 1000) {
    return NextResponse.json({ error: "Try a shorter message." }, { status: 400 });
  }

  const apiKey = process.env.GEMINI_API_KEY;
  if (!apiKey) {
    return NextResponse.json(
      { error: "The Creature isn't switched on yet -- ask the site owner to finish its setup." },
      { status: 503 }
    );
  }

  // Resolve the real plan: an active subscription's plan_key, or "free"
  // if there's no row at all, or the row exists but isn't active
  // (pending/past_due/canceled all fall back to free rather than
  // whatever they used to have -- Stripe is the only thing that ever
  // flips this back to active again).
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
    console.error("Creature plan lookup failed:", planError?.message ?? `no plan for key ${planKey}`);
    return NextResponse.json({ error: "Couldn't check your plan right now." }, { status: 503 });
  }

  const startOfMonth = new Date();
  startOfMonth.setUTCDate(1);
  startOfMonth.setUTCHours(0, 0, 0, 0);
  const { count: usedThisMonth, error: countError } = await admin
    .from("creature_messages")
    .select("id", { count: "exact", head: true })
    .eq("profile_id", profileId)
    .gte("created_at", startOfMonth.toISOString());

  if (countError || usedThisMonth == null) {
    console.error("Creature usage lookup failed:", countError?.message ?? "count was null");
    return NextResponse.json({ error: "Couldn't check your usage right now -- try again in a moment." }, { status: 503 });
  }
  if (usedThisMonth >= plan.monthly_message_cap) {
    return NextResponse.json(
      {
        error:
          plan.key === "free"
            ? `You've used all ${plan.monthly_message_cap} free messages this month -- upgrade on the Companion page for a lot more room.`
            : `You've used all ${plan.monthly_message_cap} messages your ${plan.name} plan includes this month -- it resets next month, or upgrade for more room now.`,
        capped: true,
      },
      { status: 429 }
    );
  }

  // Log the attempt before calling out to Gemini, same reasoning as the
  // Commons Guide: a slow/failed upstream call still counts against the
  // cap, protecting the budget even if someone retries a hung request.
  await admin.from("creature_messages").insert({ profile_id: profileId });

  const contents = [
    ...history.map((turn) => ({
      role: turn.role === "creature" ? "model" : "user",
      parts: [{ text: String(turn.text || "").slice(0, 1000) }],
    })),
    { role: "user", parts: [{ text: message }] },
  ];

  try {
    const res = await fetch(`${GEMINI_URL}?key=${apiKey}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        system_instruction: { parts: [{ text: SYSTEM_INSTRUCTION }] },
        contents,
        generationConfig: { maxOutputTokens: MAX_OUTPUT_TOKENS, temperature: 0.8 },
      }),
      signal: AbortSignal.timeout(20000),
    });

    if (!res.ok) {
      const body = await res.text();
      console.error("Creature Gemini API error:", res.status, body.slice(0, 300));
      return NextResponse.json({ error: "The Creature's having trouble hearing you right now -- try again in a moment." }, { status: 502 });
    }

    const json = await res.json();
    const reply = json.candidates?.[0]?.content?.parts?.[0]?.text;
    if (!reply) {
      console.error("Creature Gemini API returned no text:", JSON.stringify(json).slice(0, 300));
      return NextResponse.json({ error: "The Creature didn't quite catch that -- try asking a different way." }, { status: 502 });
    }

    return NextResponse.json({
      reply: String(reply).trim(),
      messages_used: usedThisMonth + 1,
      monthly_message_cap: plan.monthly_message_cap,
    });
  } catch (err) {
    console.error("Creature Gemini call threw:", err instanceof Error ? err.message : err);
    return NextResponse.json({ error: "The Creature's having trouble hearing you right now -- try again in a moment." }, { status: 502 });
  }
}
