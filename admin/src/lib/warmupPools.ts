// Stored warmup pool types and the names customers see: `premium` is the
// Regular pool every paid plan includes, `top` the Premium pool add-on.

import type { Tone } from "@/lib/tones";

export const WARMUP_POOL_ORDER = ["free", "premium", "top"] as const;

const POOL_LABEL: Record<string, string> = {
    free: "Free",
    premium: "Regular",
    top: "Premium",
};

const POOL_TONE: Record<string, Tone> = {
    free: "neutral",
    premium: "accent",
    top: "strong",
};

export function warmupPoolLabel(pool: string | null | undefined): string {
    if (!pool) return "";
    return POOL_LABEL[pool] ?? pool.charAt(0).toUpperCase() + pool.slice(1);
}

export function warmupPoolTone(pool: string | null | undefined): Tone {
    return (pool && POOL_TONE[pool]) || "neutral";
}

export function warmupPoolRank(pool: string): number {
    const i = (WARMUP_POOL_ORDER as readonly string[]).indexOf(pool);
    return i === -1 ? WARMUP_POOL_ORDER.length : i;
}
