"use client";

import { Suspense, useEffect, useState } from "react";
import { useRouter, useSearchParams } from "next/navigation";
import Link from "next/link";
import { supabase } from "@/lib/supabaseClient";
import { ensureSession } from "@/lib/session";
import { getTurnstileToken } from "@/lib/turnstile";
import { getCapturedRef } from "@/lib/shareAttribution";
import { usePathSignal } from "@/lib/cursorSignal";
import { AxisScores, PathKey, combineScores, pickPath } from "@/lib/paths";
import { ONBOARDING_WORLD, WORLDS } from "@/lib/worlds";
import PathOnboarding from "@/components/PathOnboarding";
import WorldField from "@/components/WorldField";
import { CARDS, cardAccent, type CardDef } from "@/lib/cards";
import { evaluateEvolution } from "@/lib/evolution";

type Stage = "gate" | "entering" | "quiz" | "arriving" | "form" | "choose-card";

// The claim-reward pool (see lib/cards.ts's CLAIM_CHOICE_CARD_IDS) --
// read straight off the catalog so a fifth choice added there shows up
// here with no further change.
const CLAIM_CHOICE_CARDS: CardDef[] = CARDS.filter((c) => c.source.type === "claim-choice");

// Same ship-silhouette cursor as the Galaxy room (see app/galaxy/page.tsx)
// -- applied here too during the colour/texture/question/inkblot picker so
// "you're flying this thing" starts the moment onboarding begins, not just
// once you reach Galaxy.
const SHIP_CURSOR =
  "url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='30' height='30' viewBox='0 0 100 100'%3E%3Cpath d='M50 4 L79 63 L50 48 L21 63 Z' fill='%23f0d9a8' stroke='%23c9a15a' stroke-width='3'/%3E%3Cpath d='M50 48 L50 95 L37 77 Z M50 48 L50 95 L63 77 Z' fill='%23c9a15a' fill-opacity='0.55'/%3E%3C/svg%3E\") 15 6, auto";

export default function LoginPage() {
  // useSearchParams needs a Suspense boundary in the app router -- this
  // page is fully client-rendered anyway, so it's a no-op in practice.
  return (
    <Suspense fallback={null}>
      <LoginPageInner />
    </Suspense>
  );
}

function LoginPageInner() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const claimMode = searchParams.get("claim") === "1";

  // Where to land after a successful sign-in -- defaults to /hub like
  // always. Only ever a same-site relative path (must start with "/"
  // and not "//", which browsers treat as protocol-relative to another
  // host) -- this comes straight from a query string, so treat it as
  // untrusted and never redirect anywhere it could point off-site. Used
  // by app/connect/page.tsx to send someone back to finish approving a
  // "Connect with Same Heart" request after they sign in.
  const nextParam = searchParams.get("next");
  const landingPath =
    nextParam && nextParam.startsWith("/") && !nextParam.startsWith("//") ? nextParam : "/hub";

  // A referral link -- /login?ref=<spark_id> (Rob, Sep 15 2026: "giving
  // people heartbeats bonus for users who join and stay"). Only ever
  // read here and handed to signUp's own metadata below; the actual
  // attribution happens server-side, inside handle_new_user() (see
  // supabase/schema.sql), which resolves this back to a real profile id
  // -- this page never trusts or stores who referred whom itself.
  const refSparkId = searchParams.get("ref");
  const refIsValid = Boolean(refSparkId && /^\d+$/.test(refSparkId));
  // Fallback for someone who first landed on a *shared content* page
  // (a thread, a community, an Exchange transmission) rather than a
  // direct /login?ref= link -- components/ShareAttributionCapture.tsx
  // already captured that Spark ID into localStorage the moment they
  // arrived; this is read once so it still counts if they navigate here
  // separately, even a while later. An explicit ?ref= on this page's own
  // URL always wins over the captured one.
  const capturedRefSparkId = refIsValid ? null : getCapturedRef()?.sparkId ?? null;
  const effectiveRefSparkId = refIsValid ? refSparkId : capturedRefSparkId;
  const effectiveRefIsValid = Boolean(effectiveRefSparkId);

  const [stage, setStage] = useState<Stage>(claimMode ? "form" : "gate");
  const [mode, setMode] = useState<"signin" | "signup">("signup");
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [arrivalMessage, setArrivalMessage] = useState("Something in you just answered.");
  const [userId, setUserId] = useState<string | null>(null);
  const [pathKey, setPathKey] = useState<PathKey | null>(null);
  const [choosingCard, setChoosingCard] = useState(false);

  const cursorSignal = usePathSignal();
  const backgroundWorld = pathKey ? WORLDS[pathKey] : ONBOARDING_WORLD;

  // Claim mode: someone already has an anonymous session (they've been
  // using the site) and followed "Claim your account" from the Hub. If
  // they're not actually anonymous -- already claimed, or somehow landed
  // here with no session at all -- skip straight past this screen.
  useEffect(() => {
    if (!claimMode) return;
    (async () => {
      const { data } = await supabase.auth.getUser();
      const user = data.user as { is_anonymous?: boolean } | null;
      if (user && user.is_anonymous === false) {
        router.replace(landingPath);
      }
      // No user at all, or genuinely anonymous: fall through and show the
      // form -- handleSubmit below does the right thing either way.
    })();
  }, [claimMode, router]);

  // Google (and any future OAuth provider) redirects back here with
  // ?oauth=1. supabase-js parses the returned token and establishes the
  // session itself; this just waits for that to land and then routes the
  // same way any other sign-in does, instead of leaving the gate showing.
  useEffect(() => {
    if (searchParams.get("oauth") !== "1") return;
    const isClaimLink = searchParams.get("claim") === "1";
    setStage("entering");
    let cancelled = false;
    (async () => {
      for (let attempt = 0; attempt < 5; attempt++) {
        const { data } = await supabase.auth.getSession();
        if (cancelled) return;
        if (data.session) {
          setUserId(data.session.user.id);
          if (isClaimLink) {
            // Same next step the email/password claim submit takes right
            // after updateUser() succeeds, below -- a reward card, not
            // the generic continueAfterEntry dispatch (which would just
            // say "Welcome back", since this account's archetype/signal
            // was already set the moment it first went anonymous).
            setStage("choose-card");
          } else {
            await continueAfterEntry(data.session.user.id);
          }
          return;
        }
        await new Promise((resolve) => setTimeout(resolve, 300));
      }
      if (!cancelled) setStage("gate");
    })();
    return () => {
      cancelled = true;
    };
  }, [searchParams]);

  async function continueAfterEntry(existingUserId: string) {
    const { data: profileData } = await supabase
      .from("profiles")
      .select("archetype")
      .eq("id", existingUserId)
      .single();

    if (profileData?.archetype) {
      setArrivalMessage("Welcome back.");
      setStage("arriving");
      setTimeout(() => router.push(landingPath), 1400);
      return;
    }

    // Signed in (or already had a session) but never finished the
    // founding sequence -- pick up right where that left off.
    setStage("quiz");
  }

  // Same button, two different Supabase calls depending on context.
  // Fresh sign-up/sign-in (claimMode false): signInWithOAuth, same as
  // any normal new-or-existing sign-in. Claiming (claimMode true): this
  // person already has an anonymous session carrying real history --
  // XP, cards, Path, Skins (see lib/session.ts's ensureSession()) --
  // and linkIdentity attaches the Google/Apple/Facebook identity to
  // THAT SAME user instead of starting a fresh one, the same "upgrade
  // in place, nothing lost" guarantee the email/password claim path
  // already gets from updateUser() below. linkIdentity needs "Enable
  // manual linking" turned on under Authentication -> Settings in
  // Supabase -- without it, Supabase refuses the call outright
  // (surfaced via the same setError(error.message) path as everything
  // else here).
  //
  // Rob, Dec 2026: "log in through google and other popular sign ins."
  // Each provider also needs its own OAuth app/client ID+secret enabled
  // under Authentication -> Providers before it works at all; until
  // then, clicking it surfaces Supabase's own "Unsupported provider"
  // error the same way.
  async function oauthRedirect(provider: "google" | "apple" | "facebook") {
    setError(null);
    const redirectTo = `${window.location.origin}/login?oauth=1${claimMode ? "&claim=1" : ""}`;
    const { error } = claimMode
      ? await supabase.auth.linkIdentity({ provider, options: { redirectTo } })
      : await supabase.auth.signInWithOAuth({ provider, options: { redirectTo } });
    if (error) setError(error.message);
  }

  async function handleGoogleSignIn() {
    await oauthRedirect("google");
  }

  async function handleAppleSignIn() {
    await oauthRedirect("apple");
  }

  async function handleFacebookSignIn() {
    await oauthRedirect("facebook");
  }

  async function openGate() {
    if (stage !== "gate") return;
    setStage("entering");

    const [{ data }] = await Promise.all([
      supabase.auth.getSession(),
      new Promise((resolve) => setTimeout(resolve, 700)),
    ]);

    if (data.session) {
      setUserId(data.session.user.id);
      await continueAfterEntry(data.session.user.id);
      return;
    }

    try {
      const session = await ensureSession();
      if (!session) throw new Error("no session");
      setUserId(session.user.id);
      setStage("quiz");
    } catch {
      // Anonymous sign-ins may not be enabled yet in Supabase, or the
      // network hiccupped -- fall back to a real account instead of
      // stranding someone on a dead screen.
      setStage("form");
    }
  }

  async function handlePathComplete(onboardingScores: AxisScores) {
    const combined = combineScores(onboardingScores, cursorSignal.axisScores);
    const { path: chosen, confidence } = pickPath(combined);
    setPathKey(chosen);

    if (userId) {
      await supabase
        .from("profiles")
        .update({
          path_key: chosen,
          path_confidence: confidence,
          path_signals: combined,
          path_assigned_at: new Date().toISOString(),
        })
        .eq("id", userId);
    }

    // Rob, Nov 13 2026: cut the "You walk like..."/"Your vessel is
    // ready" reveal screens entirely -- straight into the site the
    // moment the one question's answered, no extra tap to leave.
    // /star-day is a no-op relay straight to /hub (see that page) --
    // same landing spot every other fresh-arrival path on this page
    // already uses.
    router.push("/star-day");
  }


  // Writes the pick (service-role route -- profiles.claim_card_choice is
  // locked against direct client writes, see supabase/schema.sql), then
  // asks Evolution to grant it right away rather than waiting for the
  // Hub's own background check to catch it a moment later.
  async function handleChooseCard(cardId: string) {
    setChoosingCard(true);
    const { data: sessionData } = await supabase.auth.getSession();
    const token = sessionData.session?.access_token;
    if (!token) {
      setChoosingCard(false);
      router.push(landingPath);
      return;
    }
    try {
      await fetch("/api/claim/choose-card", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
        body: JSON.stringify({ cardId }),
      });
      await evaluateEvolution();
    } catch {
      // Even if this one request hiccups, the Hub's own quiet
      // background check (evaluateEvolution on load) will catch the
      // choice next time it runs -- nothing here is the only chance.
    }
    const chosen = CLAIM_CHOICE_CARDS.find((c) => c.id === cardId);
    setArrivalMessage(chosen ? `${chosen.name} is yours.` : "Your account is permanent now.");
    setChoosingCard(false);
    setStage("arriving");
    setTimeout(() => router.push(landingPath), 1400);
  }

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    setError(null);
    setLoading(true);

    if (claimMode) {
      const result = await supabase.auth.updateUser({ email, password });
      setLoading(false);
      if (result.error) {
        setError(result.error.message);
        return;
      }
      setStage("choose-card");
      return;
    }

    // Same invisible Turnstile check lib/session.ts already uses for
    // anonymous entry -- this covers the explicit email/password path too,
    // which never had a token before. Supabase ignores a missing/null
    // token when CAPTCHA protection isn't turned on yet, so this is safe
    // to ship ahead of flipping that setting on.
    const captchaToken = await getTurnstileToken();
    const signUpOptions: { captchaToken?: string; data?: { ref_spark_id: string } } = {};
    if (captchaToken) signUpOptions.captchaToken = captchaToken;
    if (effectiveRefIsValid) signUpOptions.data = { ref_spark_id: effectiveRefSparkId as string };

    const result =
      mode === "signup"
        ? await supabase.auth.signUp({
            email,
            password,
            options: Object.keys(signUpOptions).length > 0 ? signUpOptions : undefined,
          })
        : await supabase.auth.signInWithPassword({
            email,
            password,
            options: captchaToken ? { captchaToken } : undefined,
          });

    setLoading(false);

    if (result.error) {
      setError(result.error.message);
      return;
    }

    if (mode === "signup" && !result.data.session) {
      setError(
        "Check your inbox to confirm your email, then come back and sign in. (You can turn email confirmation off in Supabase while testing -- see the README.)"
      );
      return;
    }

    const uid = result.data.user?.id;
    if (uid) {
      setUserId(uid);
      await continueAfterEntry(uid);
      return;
    }

    setArrivalMessage(
      mode === "signup" ? "Something in you just answered." : "Welcome back."
    );
    setStage("arriving");
    setTimeout(() => router.push("/star-day"), 1400);
  }

  return (
    <main
      style={{
        minHeight: "100vh",
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        padding: "24px",
        position: "relative",
        overflow: stage === "quiz" ? "visible" : "hidden",
        cursor: stage === "quiz" ? SHIP_CURSOR : "auto",
      }}
    >
      {!claimMode && <WorldField world={backgroundWorld} />}

      <div
        aria-hidden="true"
        style={{
          position: "fixed",
          inset: 0,
          zIndex: 0,
          pointerEvents: "none",
          background:
            "radial-gradient(ellipse 60% 40% at 50% 0%, rgba(201,161,90,0.12), transparent 60%)",
        }}
      />

      <style>{`
        @keyframes gatePulse {
          0%   { transform: scale(1);    filter: drop-shadow(0 0 0 rgba(201,161,90,0.5)); }
          14%  { transform: scale(1.045); filter: drop-shadow(0 0 18px rgba(201,161,90,0.35)); }
          28%  { transform: scale(1);    filter: drop-shadow(0 0 4px rgba(201,161,90,0.25)); }
          42%  { transform: scale(1.03); filter: drop-shadow(0 0 12px rgba(201,161,90,0.2)); }
          65%  { transform: scale(1);    filter: drop-shadow(0 0 0 rgba(201,161,90,0)); }
          100% { transform: scale(1);    filter: drop-shadow(0 0 0 rgba(201,161,90,0)); }
        }
        @keyframes gateAnswer {
          0%   { transform: scale(1);    filter: drop-shadow(0 0 0 rgba(201,161,90,0.6)); }
          40%  { transform: scale(1.18); filter: drop-shadow(0 0 40px rgba(201,161,90,0.65)); }
          100% { transform: scale(1.4);  filter: drop-shadow(0 0 0 rgba(201,161,90,0)); opacity: 0; }
        }
        @keyframes fadeUp {
          from { opacity: 0; transform: translateY(10px); }
          to   { opacity: 1; transform: translateY(0); }
        }
        @keyframes fadeOut {
          from { opacity: 1; }
          to   { opacity: 0; }
        }
        .gate-mark { animation: gatePulse 2.8s ease-in-out infinite; cursor: pointer; }
        .gate-mark:hover { animation-play-state: paused; }
        .gate-mark.answering { animation: gateAnswer 0.7s ease-out forwards; cursor: default; }
        .gate-fade-out { animation: fadeOut 0.4s ease forwards; }
        .form-fade-in { animation: fadeUp 0.6s ease both; }
        @media (prefers-reduced-motion: reduce) {
          .gate-mark, .gate-mark.answering { animation: none; }
        }
      `}</style>

      <div
        style={{
          position: "relative",
          zIndex: 1,
          width: "100%",
          maxWidth: "480px",
        }}
      >
        {(stage === "gate" || stage === "entering") && (
          <div
            className={stage === "entering" ? "gate-fade-out" : undefined}
            style={{
              display: "flex",
              flexDirection: "column",
              alignItems: "center",
              gap: "22px",
              textAlign: "center",
            }}
          >
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img
              src="/mark.png"
              alt="Same Heart"
              onClick={openGate}
              className={`gate-mark${stage === "entering" ? " answering" : ""}`}
              style={{ width: "min(140px, 32vw)", height: "auto" }}
            />
            <p
              style={{
                fontFamily: "var(--font-body)",
                fontStyle: "italic",
                color: "var(--ink-dim)",
                maxWidth: "34ch",
                fontSize: "1.02rem",
                margin: 0,
              }}
            >
              A vibration, unannounced but profoundly needed.
            </p>
            <p
              style={{
                fontFamily: "var(--font-mono)",
                fontSize: "10px",
                letterSpacing: "0.14em",
                textTransform: "uppercase",
                color: "var(--ink-faint)",
                margin: 0,
              }}
            >
              Touch the mark to arrive
            </p>
            {stage === "gate" && (
              <button
                type="button"
                onClick={() => {
                  setMode("signin");
                  setStage("form");
                }}
                style={{
                  background: "none",
                  border: "none",
                  color: "var(--ink-faint)",
                  fontFamily: "var(--font-mono)",
                  fontSize: "10px",
                  letterSpacing: "0.08em",
                  textDecoration: "underline",
                  cursor: "pointer",
                  marginTop: "-8px",
                }}
              >
                Already have an account? Sign in
              </button>
            )}
          </div>
        )}

        {stage === "quiz" && (
          <div className="form-fade-in" style={{ textAlign: "center" }}>
            <p
              style={{
                position: "relative",
                zIndex: 10,
                fontFamily: "var(--font-display)",
                fontSize: "11px",
                letterSpacing: "0.2em",
                textTransform: "uppercase",
                color: "var(--gold)",
                marginBottom: "26px",
              }}
            >
              Same Heart&trade; &middot; First Signal
            </p>
            <PathOnboarding onComplete={handlePathComplete} />
          </div>
        )}

        {stage === "form" && (
          <form
            onSubmit={handleSubmit}
            className="form-fade-in"
            style={{
              width: "100%",
              display: "flex",
              flexDirection: "column",
              gap: "14px",
            }}
          >
            <Link href="/galaxy" style={{ display: "block", margin: "0 auto 4px", width: "56px" }}>
              {/* eslint-disable-next-line @next/next/no-img-element */}
              <img
                src="/mark.png"
                alt="Same Heart -- back to home"
                style={{ width: "56px", height: "auto", cursor: "pointer" }}
              />
            </Link>
            <p
              style={{
                fontFamily: "var(--font-display)",
                fontSize: "11px",
                letterSpacing: "0.16em",
                textTransform: "uppercase",
                color: "var(--gold)",
                textAlign: "center",
                marginBottom: "6px",
              }}
            >
              Same Heart&trade;
            </p>
            <h1
              style={{
                fontFamily: "var(--font-display)",
                fontWeight: 700,
                fontSize: "1.4rem",
                textAlign: "center",
                margin: "0 0 8px",
              }}
            >
              {claimMode ? "Claim your account" : mode === "signup" ? "Arrive" : "Welcome back"}
            </h1>
            {claimMode && (
              <p
                style={{
                  fontFamily: "var(--font-body)",
                  fontStyle: "italic",
                  color: "var(--ink-dim)",
                  textAlign: "center",
                  fontSize: "0.9rem",
                  margin: "0 0 6px",
                }}
              >
                Everything you've already done stays exactly as it is -- this
                just makes it recoverable on another device.
              </p>
            )}

            {(
              <>
                <button
                  type="button"
                  onClick={handleGoogleSignIn}
                  style={googleButtonStyle}
                >
                  <svg width="18" height="18" viewBox="0 0 18 18" aria-hidden="true">
                    <path fill="#4285F4" d="M17.64 9.2c0-.64-.06-1.25-.16-1.84H9v3.48h4.84a4.14 4.14 0 0 1-1.8 2.72v2.26h2.92c1.7-1.57 2.68-3.88 2.68-6.62z" />
                    <path fill="#34A853" d="M9 18c2.43 0 4.47-.8 5.96-2.18l-2.92-2.26c-.81.54-1.85.86-3.04.86-2.34 0-4.32-1.58-5.03-3.7H.96v2.33A9 9 0 0 0 9 18z" />
                    <path fill="#FBBC05" d="M3.97 10.72A5.4 5.4 0 0 1 3.68 9c0-.6.1-1.18.29-1.72V4.95H.96A9 9 0 0 0 0 9c0 1.45.35 2.83.96 4.05l3.01-2.33z" />
                    <path fill="#EA4335" d="M9 3.58c1.32 0 2.51.45 3.44 1.35l2.59-2.59C13.46.89 11.43 0 9 0A9 9 0 0 0 .96 4.95l3.01 2.33C4.68 5.16 6.66 3.58 9 3.58z" />
                  </svg>
                  Continue with Google
                </button>
                <button
                  type="button"
                  onClick={handleAppleSignIn}
                  style={{ ...googleButtonStyle, background: "#000", color: "#fff", border: "1px solid #000" }}
                >
                  <svg width="16" height="16" viewBox="0 0 814 1000" aria-hidden="true" fill="#fff">
                    <path d="M788.1 340.9c-5.8 4.5-108.2 62.2-108.2 190.5 0 148.4 130.3 200.9 134.2 202.2-.6 3.2-20.7 71.9-68.7 141.9-42.8 61.6-87.5 123.1-155.5 123.1s-85.5-39.5-163.9-39.5c-76.4 0-103.6 40.8-165.9 40.8s-105.6-57-155.5-127C46.7 790.7 0 663 0 541.8c0-194.4 126.4-297.5 250.8-297.5 66.1 0 121.2 43.4 162.7 43.4 39.5 0 101.1-46 176.3-46 28.5 0 130.9 2.6 198.3 99.2zm-234-181.5c31.1-36.9 53.1-88.1 53.1-139.3 0-7.1-.6-14.3-1.9-20.1-50.6 1.9-110.8 33.7-147.1 75.8-28.5 32.4-55.1 83.6-55.1 135.5 0 7.8 1.3 15.6 1.9 18.1 3.2.6 8.4 1.3 13.6 1.3 45.4 0 102.5-30.4 135.5-71.3z" />
                  </svg>
                  Continue with Apple
                </button>
                <button
                  type="button"
                  onClick={handleFacebookSignIn}
                  style={{ ...googleButtonStyle, background: "#1877F2", color: "#fff", border: "1px solid #1877F2" }}
                >
                  <svg width="18" height="18" viewBox="0 0 24 24" aria-hidden="true" fill="#fff">
                    <path d="M22 12.06C22 6.5 17.52 2 12 2S2 6.5 2 12.06c0 5.02 3.66 9.18 8.44 9.94v-7.03H7.9v-2.91h2.54V9.85c0-2.51 1.49-3.9 3.77-3.9 1.09 0 2.24.2 2.24.2v2.46h-1.26c-1.24 0-1.63.77-1.63 1.56v1.87h2.78l-.45 2.91h-2.33V22c4.78-.76 8.44-4.92 8.44-9.94z" />
                  </svg>
                  Continue with Facebook
                </button>
                <div style={dividerStyle}>
                  <span style={dividerLineStyle} />
                  <span style={{ fontFamily: "var(--font-mono)", fontSize: "10px", letterSpacing: "0.08em", color: "var(--ink-faint)" }}>OR</span>
                  <span style={dividerLineStyle} />
                </div>
              </>
            )}

            <input
              type="email"
              required
              placeholder="your@email.com"
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              style={inputStyle}
            />
            <input
              type="password"
              required
              minLength={6}
              placeholder="password (6+ characters)"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              style={inputStyle}
            />

            {error && (
              <p style={{ color: "var(--rose)", fontSize: "0.85rem", fontFamily: "var(--font-body)" }}>
                {error}
              </p>
            )}

            <button type="submit" disabled={loading} style={buttonStyle}>
              {loading ? "…" : claimMode ? "Claim account" : mode === "signup" ? "Create account" : "Sign in"}
            </button>

            {!claimMode && (
              <button
                type="button"
                onClick={() => {
                  setError(null);
                  setMode(mode === "signup" ? "signin" : "signup");
                }}
                style={{
                  background: "none",
                  border: "none",
                  color: "var(--ink-dim)",
                  fontFamily: "var(--font-mono)",
                  fontSize: "11px",
                  letterSpacing: "0.04em",
                  cursor: "pointer",
                  marginTop: "4px",
                }}
              >
                {mode === "signup" ? "Already have an account? Sign in" : "New here? Create an account"}
              </button>
            )}
          </form>
        )}

        {stage === "choose-card" && (
          <div className="form-fade-in" style={{ textAlign: "center", maxWidth: "420px" }}>
            <p
              style={{
                fontFamily: "var(--font-display)",
                fontWeight: 700,
                fontSize: "1.1rem",
                color: "var(--ink)",
                margin: "0 0 6px",
              }}
            >
              Your account is permanent now.
            </p>
            <p
              style={{
                fontFamily: "var(--font-body)",
                color: "var(--ink-dim)",
                fontSize: "0.88rem",
                margin: "0 0 20px",
              }}
            >
              Pick one to keep -- not necessarily the Path you were already given, just whichever one's you.
            </p>
            <div
              style={{
                display: "grid",
                gridTemplateColumns: "repeat(2, 1fr)",
                gap: "10px",
              }}
            >
              {CLAIM_CHOICE_CARDS.map((card) => {
                const accent = cardAccent(card);
                return (
                  <button
                    key={card.id}
                    type="button"
                    disabled={choosingCard}
                    onClick={() => handleChooseCard(card.id)}
                    style={{
                      background: "var(--panel)",
                      border: `2px solid ${accent}`,
                      borderRadius: "10px",
                      padding: "14px 10px",
                      cursor: choosingCard ? "default" : "pointer",
                      opacity: choosingCard ? 0.6 : 1,
                      textAlign: "left",
                      display: "flex",
                      flexDirection: "column",
                      gap: "4px",
                    }}
                  >
                    <span
                      style={{
                        fontFamily: "var(--font-display)",
                        fontWeight: 700,
                        fontSize: "0.88rem",
                        color: accent,
                      }}
                    >
                      {card.name}
                    </span>
                    {card.blurb && (
                      <span
                        style={{
                          fontFamily: "var(--font-body)",
                          fontStyle: "italic",
                          fontSize: "0.72rem",
                          color: "var(--ink-dim)",
                        }}
                      >
                        {card.blurb}
                      </span>
                    )}
                  </button>
                );
              })}
            </div>
          </div>
        )}

        {stage === "arriving" && (
          <p
            className="form-fade-in"
            style={{
              fontFamily: "var(--font-body)",
              fontStyle: "italic",
              color: "var(--ink)",
              fontSize: "1.15rem",
              maxWidth: "30ch",
              textAlign: "center",
              margin: "0 auto",
            }}
          >
            {arrivalMessage}
          </p>
        )}
      </div>
    </main>
  );
}

const inputStyle: React.CSSProperties = {
  background: "var(--panel)",
  border: "1px solid var(--border)",
  borderRadius: "10px",
  padding: "12px 14px",
  color: "var(--ink)",
  fontFamily: "var(--font-body)",
  fontSize: "0.95rem",
};

const buttonStyle: React.CSSProperties = {
  background: "var(--gold)",
  border: "none",
  borderRadius: "999px",
  padding: "12px 18px",
  color: "var(--void)",
  fontFamily: "var(--font-display)",
  fontWeight: 600,
  cursor: "pointer",
  marginTop: "6px",
};

const googleButtonStyle: React.CSSProperties = {
  display: "flex",
  alignItems: "center",
  justifyContent: "center",
  gap: "10px",
  background: "var(--panel)",
  border: "1px solid var(--border)",
  borderRadius: "10px",
  padding: "11px 14px",
  color: "var(--ink)",
  fontFamily: "var(--font-body)",
  fontSize: "0.92rem",
  fontWeight: 500,
  cursor: "pointer",
};

const dividerStyle: React.CSSProperties = {
  display: "flex",
  alignItems: "center",
  gap: "10px",
  margin: "2px 0",
};

const dividerLineStyle: React.CSSProperties = {
  flex: 1,
  height: "1px",
  background: "var(--border)",
};
