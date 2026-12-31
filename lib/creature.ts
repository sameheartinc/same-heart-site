// Shared types for Same Heart Creature -- the paid AI companion (Rob,
// Dec 2026). Pricing/caps displayed here are for UI convenience only;
// the server routes (app/api/creature/*) always re-read the real
// numbers from the creature_plans table and never trust anything a
// client sends, same trust model as lib/sponsorship.ts.

export interface CreaturePlan {
  key: string;
  name: string;
  price_cents: number;
  monthly_message_cap: number;
  sort_order: number;
}

export interface CreatureStatus {
  plan_key: string;
  plan_name: string;
  monthly_message_cap: number;
  messages_used: number;
  messages_remaining: number;
}

export function formatPriceCents(cents: number): string {
  if (cents === 0) return "Free";
  return `$${(cents / 100).toFixed(2)}/mo`;
}
