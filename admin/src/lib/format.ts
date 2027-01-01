// Number, money and date formats shared by the analytics screens. Dates from
// the analytics endpoints name UTC days, so they are always shown in UTC.

const whole = new Intl.NumberFormat("en-US");
const compact = new Intl.NumberFormat("en-US", { notation: "compact", maximumFractionDigits: 1 });
const dollars = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD", maximumFractionDigits: 0 });

export function formatNum(n: number | null | undefined): string {
    return n == null || Number.isNaN(n) ? "—" : whole.format(n);
}

export function formatCompact(n: number): string {
    return Math.abs(n) < 10_000 ? whole.format(n) : compact.format(n);
}

export function formatCents(cents: number | null | undefined): string {
    return cents == null ? "—" : dollars.format(cents / 100);
}

export function formatShare(part: number, total: number): string {
    if (total <= 0) return "—";
    const pct = (part / total) * 100;
    return `${pct > 0 && pct < 10 ? pct.toFixed(1) : Math.round(pct)}%`;
}

export type Bucket = "day" | "week" | "month";

export function formatBucket(iso: string, bucket: Bucket, long = false): string {
    const date = new Date(iso);
    if (bucket === "month") {
        return date.toLocaleDateString("en-US", { month: "short", year: long ? "numeric" : "2-digit", timeZone: "UTC" });
    }
    const day = date.toLocaleDateString("en-US", {
        ...(long && bucket === "day" ? { weekday: "short" } : {}),
        month: "short",
        day: "numeric",
        timeZone: "UTC",
    });
    return long && bucket === "week" ? `Week of ${day}` : day;
}
