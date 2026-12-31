"use client";

import { useEffect, useState } from "react";
import { useRouter, useSearchParams } from "next/navigation";
import { Suspense } from "react";
import { supabase } from "@/lib/supabaseClient";
import PageLoading from "@/components/PageLoading";
import { formatPriceCents, type CreaturePlan, type CreatureStatus } from "@/lib/creature";

// The Companion page -- Rob, Dec 2026: the pricing/plan-management home
// for Same Heart Creature. The actual chat lives in the floating
// components/CreatureCompanion.tsx widget (mounted site-wide in
// app/layout.tsx); this page is where someone checks their usage and
// upgrades. Reached from the Galaxy's own "Companion" node
// (lib/galaxyNodes.ts).
function CompanionPageInner() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const [checking, setChecking] = useState(true);
  const [status, setStatus] = useState<CreatureStatus | null>(null);
  const [plans, setPlans] = useState<CreaturePlan[]>([]);
  const [busyPlan, setBusyPlan] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const checkoutNote = searchParams.get("checkout");

  useEffect(() => {
    (async () => {
      const { data: userData } = await supabase.auth.getUser();
      if (!userData.user) {
        router.replace("/login");
        return;
      }

      const { data: sessionData } = await supabase.auth.getSession();
      const token = sessionData.session?.access_token;

      const [statusRes, plansRes] = await Promise.all([
        token
          ? fetch("/api/creature/status", { headers: { authorization: `Bearer ${token}` } }).then((r) => r.json())
          : Promise.resolve(null),
        supabase.from("creature_plans").select("key, name, price_cents, monthly_message_cap, sort_order").eq("active", true).order("sort_order"),
      ]);

      if (statusRes && !statusRes.error) setStatus(statusRes);
      if (plansRes.data) setPlans(plansRes.data as CreaturePlan[]);
      setChecking(false);
    })();
  }, [router]);

  async function upgrade(planKey: string) {
    setError(null);
    setBusyPlan(planKey);
    try {
      const { data: sessionData } = await supabase.auth.getSession();
      const token = sessionData.session?.access_token;
      if (!token) {
        router.replace("/login");
        return;
      }
      const res = await fetch("/api/creature/checkout", {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${token}` },
        body: JSON.stringify({ planKey }),
      });
      const json = await res.json();
      if (!res.ok) {
        setError(json.error || "Couldn't start checkout.");
        setBusyPlan(null);
        return;
      }
      window.location.href = json.url;
    } catch {
      setError("Couldn't reach checkout -- check your connection and try again.");
      setBusyPlan(null);
    }
  }

  if (checking) return <PageLoading />;

  return (
    <main
      style={{
        minHeight: "100vh",
        padding: "48px 20px 80px",
        display: "flex",
        flexDirection: "column",
        alignItems: "center",
        gap: "28px",
      }}
    >
      <div style={{ textAlign: "center", maxWidth: "520px" }}>
        <h1
          style={{
            fontFamily: "var(--font-display)",
            fontWeight: 700,
            fontSize: "1.8rem",
            margin: "0 0 8px",
            color: "#e38b6f",
          }}
        >
          Your Creature
        </h1>
        <p style={{ fontFamily: "var(--font-body)", color: "var(--ink-dim)", fontSize: "0.95rem", margin: 0 }}>
          A companion that's always in your pocket on Same Heart -- look for the
          glowing mark in the corner of any page. More room to talk comes with a
          paid plan; nothing here ever auto-upgrades you without a real checkout.
        </p>
      </div>

      {checkoutNote === "success" && (
        <p style={{ color: "#6fcf97", fontFamily: "var(--font-body)", fontSize: "0.9rem" }}>
          You're upgraded -- thank you.
        </p>
      )}
      {checkoutNote === "cancelled" && (
        <p style={{ color: "var(--ink-dim)", fontFamily: "var(--font-body)", fontSize: "0.9rem" }}>
          Checkout cancelled -- no charge was made.
        </p>
      )}
      {error && (
        <p style={{ color: "#e0703a", fontFamily: "var(--font-body)", fontSize: "0.9rem" }}>{error}</p>
      )}

      {status && (
        <div
          style={{
            background: "var(--panel)",
            border: "1px solid var(--border)",
            borderRadius: "14px",
            padding: "16px 20px",
            textAlign: "center",
          }}
        >
          <p style={{ margin: 0, fontFamily: "var(--font-mono)", fontSize: "11px", letterSpacing: "0.06em", color: "var(--ink-faint)", textTransform: "uppercase" }}>
            Current plan
          </p>
          <p style={{ margin: "4px 0 0", fontFamily: "var(--font-display)", fontWeight: 700, fontSize: "1.1rem" }}>
            {status.plan_name} -- {status.messages_used} / {status.monthly_message_cap} messages used this month
          </p>
        </div>
      )}

      <div
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))",
          gap: "16px",
          width: "100%",
          maxWidth: "900px",
        }}
      >
        {plans.map((plan) => {
          const isCurrent = status?.plan_key === plan.key;
          return (
            <div
              key={plan.key}
              style={{
                background: "var(--panel)",
                border: isCurrent ? "1px solid #e38b6f" : "1px solid var(--border)",
                borderRadius: "16px",
                padding: "22px 18px",
                display: "flex",
                flexDirection: "column",
                gap: "10px",
                alignItems: "center",
                textAlign: "center",
              }}
            >
              <p style={{ margin: 0, fontFamily: "var(--font-display)", fontWeight: 700, fontSize: "1.2rem" }}>{plan.name}</p>
              <p style={{ margin: 0, fontFamily: "var(--font-display)", fontWeight: 700, fontSize: "1.5rem", color: "#e38b6f" }}>
                {formatPriceCents(plan.price_cents)}
              </p>
              <p style={{ margin: 0, fontFamily: "var(--font-body)", color: "var(--ink-dim)", fontSize: "0.85rem" }}>
                {plan.monthly_message_cap.toLocaleString()} messages / month
              </p>
              {plan.price_cents === 0 ? (
                <p style={{ margin: "8px 0 0", fontFamily: "var(--font-mono)", fontSize: "11px", color: "var(--ink-faint)" }}>
                  {isCurrent ? "Current plan" : "Default plan"}
                </p>
              ) : (
                <button
                  type="button"
                  onClick={() => upgrade(plan.key)}
                  disabled={isCurrent || busyPlan !== null}
                  style={{
                    marginTop: "8px",
                    background: isCurrent ? "var(--void)" : "#e38b6f",
                    color: isCurrent ? "var(--ink-dim)" : "#2a160f",
                    border: "none",
                    borderRadius: "10px",
                    padding: "10px 18px",
                    fontFamily: "var(--font-display)",
                    fontWeight: 700,
                    fontSize: "0.85rem",
                    cursor: isCurrent || busyPlan !== null ? "default" : "pointer",
                    opacity: busyPlan && busyPlan !== plan.key ? 0.6 : 1,
                  }}
                >
                  {isCurrent ? "Current plan" : busyPlan === plan.key ? "…" : "Upgrade"}
                </button>
              )}
            </div>
          );
        })}
      </div>
    </main>
  );
}

export default function CompanionPage() {
  return (
    <Suspense fallback={<PageLoading />}>
      <CompanionPageInner />
    </Suspense>
  );
}
