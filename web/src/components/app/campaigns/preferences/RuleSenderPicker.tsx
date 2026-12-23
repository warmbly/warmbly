// The senders a provider rule names: whole providers, single mailboxes, or both.
// Same chip box, search header and checkbox rows as SenderSelector.

import React from "react";
import { AnimatePresence, motion } from "framer-motion";
import { PlusIcon, XIcon } from "lucide-react";
import useClickOutside from "@/hooks/useClickOutside";
import useFlipPlacement from "@/hooks/useFlipPlacement";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import { CheckSquare } from "@/components/ui/check-square";
import ProviderLogo from "@/components/app/emails/ProviderLogo";
import { ESP_FAMILIES, espProviderLabel, mailboxHost } from "@/lib/espRules";

export default function RuleSenderPicker({
    label,
    senders,
    mailboxes,
    pool,
    allMailboxes,
    loading,
    onChange,
}: {
    label: string;
    senders: string[];
    mailboxes: string[];
    /** The campaign's mailboxes, which are the ones worth picking. */
    pool: Inbox[];
    /** Every mailbox, to name one that has left the campaign. */
    allMailboxes: Inbox[];
    loading: boolean;
    onChange: (next: { senders: string[]; mailboxes: string[] }) => void;
}) {
    const [open, setOpen] = React.useState(false);
    const [query, setQuery] = React.useState("");
    const ref = React.useRef<HTMLDivElement>(null);
    const triggerRef = React.useRef<HTMLButtonElement>(null);
    const boxRef = React.useRef<HTMLDivElement>(null);
    useClickOutside(open, () => setOpen(false), [triggerRef, ref]);
    const placement = useFlipPlacement(boxRef, open, 300);

    const byId = React.useMemo(() => new Map(allMailboxes.map((m) => [m.id, m])), [allMailboxes]);
    // Families always, plus the single providers this campaign really sends from.
    const providers = React.useMemo(() => {
        const hosts = new Set([...pool.map(mailboxHost), ...senders].filter((h) => h && h !== "other"));
        for (const f of ESP_FAMILIES) hosts.delete(f);
        return [...ESP_FAMILIES, ...[...hosts].sort((a, b) => espProviderLabel(a).localeCompare(espProviderLabel(b)))];
    }, [pool, senders]);
    const rows = React.useMemo(() => {
        const inPool = new Set(pool.map((m) => m.id));
        return [...pool, ...mailboxes.filter((id) => !inPool.has(id)).flatMap((id) => byId.get(id) ?? [])];
    }, [pool, mailboxes, byId]);

    const q = query.trim().toLowerCase();
    const shownProviders = providers.filter((p) => espProviderLabel(p).toLowerCase().includes(q));
    const shownMailboxes = rows.filter((m) => m.email.toLowerCase().includes(q) || (m.name ?? "").toLowerCase().includes(q));

    const flip = (list: string[], v: string) => (list.includes(v) ? list.filter((x) => x !== v) : [...list, v]);
    const toggleProvider = (p: string) => onChange({ senders: flip(senders, p), mailboxes });
    const toggleMailbox = (id: string) => onChange({ senders, mailboxes: flip(mailboxes, id) });
    const empty = senders.length === 0 && mailboxes.length === 0;

    return (
        <div ref={ref} className="relative">
            <div ref={boxRef} className="flex min-h-[34px] flex-wrap items-center gap-1 rounded-md border border-slate-200 bg-white px-2 py-1.5">
                {senders.map((p) => (
                    <Chip key={p} logo={p} label={`All ${espProviderLabel(p)} mailboxes`} onRemove={() => toggleProvider(p)} />
                ))}
                {mailboxes.map((id) => {
                    const m = byId.get(id);
                    return <Chip key={id} logo={m ? mailboxHost(m) : ""} label={m?.email ?? (loading ? "Loading…" : "Removed mailbox")} onRemove={() => toggleMailbox(id)} />;
                })}
                <button
                    ref={triggerRef}
                    type="button"
                    aria-label={label}
                    aria-expanded={open}
                    onClick={() => setOpen((o) => !o)}
                    className="inline-flex h-6 items-center gap-1 rounded border border-dashed border-slate-300 px-1.5 text-[11px] font-medium text-slate-500 transition-colors hover:border-slate-400 hover:text-slate-700"
                >
                    <PlusIcon className="h-2.5 w-2.5" />
                    {empty ? "Pick providers or mailboxes" : "Add"}
                </button>
            </div>

            <AnimatePresence>
                {open && (
                    <motion.div
                        data-floating="true"
                        initial={{ opacity: 0, y: placement === "top" ? 4 : -4 }}
                        animate={{ opacity: 1, y: 0 }}
                        exit={{ opacity: 0, y: placement === "top" ? 4 : -4 }}
                        transition={{ duration: 0.12 }}
                        className={`absolute left-0 right-0 z-30 overflow-hidden rounded-md border border-slate-200 bg-white shadow-[0_12px_32px_-8px_rgba(15,23,42,0.18)] ${
                            placement === "top" ? "bottom-full mb-1" : "top-full mt-1"
                        }`}
                    >
                        <div className="border-b border-slate-200 px-2 py-1.5">
                            <input
                                value={query}
                                onChange={(e) => setQuery(e.target.value)}
                                placeholder="Search providers or mailboxes…"
                                aria-label="Search providers or mailboxes"
                                autoFocus
                                className="h-5 w-full bg-transparent text-[12px] text-slate-900 outline-none placeholder:text-slate-400"
                            />
                        </div>
                        <div className="max-h-60 overflow-y-auto py-1">
                            {shownProviders.length > 0 && <SectionLabel>Every mailbox on</SectionLabel>}
                            {shownProviders.map((p) => (
                                <Row key={p} checked={senders.includes(p)} logo={p} label={espProviderLabel(p)} onToggle={() => toggleProvider(p)} />
                            ))}
                            {shownMailboxes.length > 0 && <SectionLabel>One mailbox</SectionLabel>}
                            {shownMailboxes.map((m) => (
                                <Row key={m.id} checked={mailboxes.includes(m.id)} logo={mailboxHost(m)} label={m.email} onToggle={() => toggleMailbox(m.id)} />
                            ))}
                            {shownProviders.length + shownMailboxes.length === 0 && (
                                <div className="px-3 py-3 text-center text-[11.5px] text-slate-400">No matches.</div>
                            )}
                        </div>
                    </motion.div>
                )}
            </AnimatePresence>
        </div>
    );
}

function SectionLabel({ children }: { children: React.ReactNode }) {
    return <div className="px-2.5 pb-1 pt-1.5 text-[10px] uppercase tracking-[0.14em] text-slate-400">{children}</div>;
}

function Row({ checked, logo, label, onToggle }: { checked: boolean; logo: string; label: string; onToggle: () => void }) {
    return (
        <button
            type="button"
            role="checkbox"
            aria-checked={checked}
            onClick={onToggle}
            className="flex h-7 w-full items-center gap-2 px-2.5 text-[12px] text-slate-700 transition-colors hover:bg-slate-100"
        >
            <CheckSquare checked={checked} />
            <ProviderLogo id={logo} size="xs" framed={false} />
            <span className="truncate">{label}</span>
        </button>
    );
}

function Chip({ logo, label, onRemove }: { logo: string; label: string; onRemove: () => void }) {
    return (
        <span className="inline-flex h-6 min-w-0 max-w-full items-center gap-1.5 rounded border border-slate-200 bg-slate-50 pl-1.5 pr-1 text-[11px] font-medium text-slate-700">
            <ProviderLogo id={logo} size="xs" framed={false} />
            <span className="max-w-[220px] truncate">{label}</span>
            <button type="button" onClick={onRemove} aria-label={`Remove ${label}`} className="shrink-0 text-slate-400 hover:text-slate-700">
                <XIcon className="h-2.5 w-2.5" />
            </button>
        </span>
    );
}
