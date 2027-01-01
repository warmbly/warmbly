// The fields an API key is made of, shared by the create dialog and the key drawer's edit form.

import React from "react";
import { CheckIcon, MinusIcon, PlusIcon } from "lucide-react";

import type APIPermission from "@/lib/api/models/app/apikeys/APIPermission";
import { anyBits } from "@/lib/bitmask";

/** Splits a comma-, space- or newline-separated address list. */
export function parseIPs(raw: string): string[] {
    return raw.split(/[\s,]+/).filter(Boolean);
}

export function Field({
    label,
    hint,
    optional,
    children,
}: {
    label: string;
    hint?: string;
    optional?: boolean;
    children: React.ReactNode;
}) {
    return (
        <div>
            <div className="flex items-center gap-2 mb-1">
                <label className="text-[11px] uppercase tracking-[0.14em] text-slate-500 font-medium">
                    {label}
                </label>
                {optional && (
                    <span className="text-[10px] text-slate-400 font-mono">optional</span>
                )}
            </div>
            {children}
            {hint && <p className="text-[10.5px] text-slate-400 mt-1 leading-relaxed">{hint}</p>}
        </div>
    );
}

export function RateLimitSetter({ value, onChange }: { value: number; onChange: (v: number) => void }) {
    const clamp = (n: number) => Math.max(1, Math.min(10000, Math.round(n) || 1));
    const presets = [30, 60, 120, 600, 1000];
    const stepBtn =
        "w-8 h-8 rounded-md border border-slate-200 text-slate-500 hover:text-slate-900 hover:border-slate-300 inline-flex items-center justify-center transition-colors disabled:opacity-40 disabled:hover:text-slate-500 disabled:hover:border-slate-200";

    return (
        <div className="rounded-lg border border-slate-200 bg-white px-3 py-3">
            <div className="flex items-center justify-center gap-3">
                <button type="button" onClick={() => onChange(clamp(value - 10))} disabled={value <= 1} className={stepBtn} aria-label="Decrease by 10">
                    <MinusIcon className="w-3.5 h-3.5" />
                </button>
                <div className="flex items-baseline gap-1.5">
                    <input
                        type="number"
                        min={1}
                        max={10000}
                        value={value}
                        onChange={(e) => onChange(clamp(Number(e.target.value)))}
                        className="w-[74px] text-center text-[22px] font-semibold tabular-nums text-slate-900 bg-transparent outline-none [appearance:textfield] [&::-webkit-outer-spin-button]:appearance-none [&::-webkit-inner-spin-button]:appearance-none"
                    />
                    <span className="text-[11px] text-slate-400 whitespace-nowrap">req / min</span>
                </div>
                <button type="button" onClick={() => onChange(clamp(value + 10))} disabled={value >= 10000} className={stepBtn} aria-label="Increase by 10">
                    <PlusIcon className="w-3.5 h-3.5" />
                </button>
            </div>

            <input
                type="range"
                min={1}
                max={1000}
                step={1}
                value={Math.min(value, 1000)}
                onChange={(e) => onChange(clamp(Number(e.target.value)))}
                className="w-full mt-3 h-1.5 accent-sky-600 cursor-pointer"
            />

            <div className="flex items-center justify-center gap-1.5 mt-2.5">
                {presets.map((v) => (
                    <button
                        key={v}
                        type="button"
                        onClick={() => onChange(v)}
                        className={`h-6 px-2.5 rounded-md text-[11px] tabular-nums transition-colors ${
                            value === v
                                ? "bg-sky-600 text-white"
                                : "border border-slate-200 text-slate-600 hover:text-slate-900 hover:border-slate-300"
                        }`}
                    >
                        {v >= 1000 ? "1k" : v}
                    </button>
                ))}
            </div>
        </div>
    );
}

export function IPListInput({ value, onChange }: { value: string; onChange: (v: string) => void }) {
    return (
        <textarea
            value={value}
            onChange={(e) => onChange(e.target.value)}
            rows={2}
            placeholder="203.0.113.10, 198.51.100.0/24"
            className="w-full px-2.5 py-1.5 rounded-md border border-slate-200 focus:border-sky-400 focus:ring-1 focus:ring-sky-200 outline-none text-[12px] text-slate-900 placeholder:text-slate-400 resize-none font-mono"
        />
    );
}

export function PermissionMatrix({
    permissions,
    bitmask,
    onToggle,
    className = "max-h-56",
}: {
    permissions: APIPermission[];
    bitmask: number;
    onToggle: (value: number) => void;
    className?: string;
}) {
    const grouped = React.useMemo(() => {
        const out: Record<string, APIPermission[]> = {};
        for (const p of permissions) {
            (out[p.category] ?? (out[p.category] = [])).push(p);
        }
        return out;
    }, [permissions]);

    // Render the known categories in a sensible order, then ANY others the API
    // returns — so a new/renamed category can never silently hide its scopes.
    const categories = React.useMemo(() => {
        const known = ["read", "write", "bulk", "special"];
        const ordered = known.filter((c) => grouped[c]?.length);
        const extra = Object.keys(grouped).filter((c) => !known.includes(c));
        return [...ordered, ...extra];
    }, [grouped]);

    return (
        <div className={`rounded-md border border-slate-200 divide-y divide-slate-200/60 overflow-y-auto ${className}`}>
            {categories.map((cat) =>
                grouped[cat] && grouped[cat].length > 0 ? (
                    <div key={cat}>
                        <div className="px-2.5 py-1.5 bg-slate-50/60 text-[10px] uppercase tracking-[0.14em] text-slate-500 font-medium">
                            {cat}
                        </div>
                        <div>
                            {grouped[cat].map((p) => {
                                const on = anyBits(bitmask, p.value);
                                return (
                                    <button
                                        key={p.name}
                                        type="button"
                                        role="checkbox"
                                        aria-checked={on}
                                        onClick={() => onToggle(p.value)}
                                        className="w-full px-2.5 py-1.5 flex items-center gap-2 hover:bg-slate-50 text-left transition-colors"
                                    >
                                        <div
                                            className={`w-3.5 h-3.5 rounded border flex items-center justify-center transition-colors shrink-0 ${
                                                on
                                                    ? "border-sky-600 bg-sky-600 text-white"
                                                    : "border-slate-300 bg-white"
                                            }`}
                                        >
                                            {on && <CheckIcon className="w-2.5 h-2.5" strokeWidth={3} />}
                                        </div>
                                        <span className="font-mono text-[11px] text-slate-900">{p.name}</span>
                                        <span className="text-[10.5px] text-slate-500 truncate">{p.description}</span>
                                    </button>
                                );
                            })}
                        </div>
                    </div>
                ) : null,
            )}
        </div>
    );
}
