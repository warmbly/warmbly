import { useEffect, useState } from "react";
import { MANAGED_RECEIVING_NOTICE } from "@/lib/diagnosticParticipation";
import { AnimatePresence, motion } from "framer-motion";
import { FlameIcon, InfoIcon, XIcon } from "lucide-react";
import toast from "react-hot-toast/headless";
import { useQueryClient } from "@tanstack/react-query";
import { Label, NumberInput, TextInput } from "@/components/ui/field";
import { OptionSelect, SettingRow, Toggle } from "@/components/app/campaigns/preferences/components/CampaignPreferenceBoolBox";
import TimeSelect from "@/components/ui/TimeSelect";
import WarmupDaysPicker from "./WarmupDaysPicker";
import { Loading } from "@/components/loader";
import updateEmail from "@/lib/api/client/app/emails/updateEmail";
import warmupLifecycle from "@/lib/api/client/app/emails/warmupLifecycle";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import { cloudLinkScope, invalidateWarmupReports } from "@/lib/api/hooks/app/cloudlink/warmupReports";

// Bulk warmup-start dialog. Lets the user optionally apply one set of warmup
// settings to every selected mailbox before starting — useful when onboarding a
// batch of new inboxes that should all ramp the same way.
export default function BulkWarmupDialog({
    open,
    ids,
    onClose,
    onComplete,
    ownershipPending,
    allowFollow = true,
}: {
    open: boolean;
    ids: string[];
    onClose: () => void;
    onComplete: (ids: string[]) => void;
    ownershipPending: boolean;
    allowFollow?: boolean;
}) {
    const queryClient = useQueryClient();
    const [customize, setCustomize] = useState(true);
    const [busy, setBusy] = useState(false);

    const [volume, setVolume] = useState<"auto" | "manual">("auto");
    const [base, setBase] = useState(10);
    const [increase, setIncrease] = useState(1);
    const [max, setMax] = useState(40);
    const [replyRate, setReplyRate] = useState(30);
    const [startTime, setStartTime] = useState("08:00");
    const [endTime, setEndTime] = useState("20:00");
    const [days, setDays] = useState<number | null>(null);
    const [placement, setPlacement] = useState<"folder" | "inbox" | "archive">("folder");
    const [folder, setFolder] = useState("");

    const n = ids.length;
    const mailboxes = `${n} mailbox${n === 1 ? "" : "es"}`;

    // Escape closes the dialog unless a popover or the confirm is on top of it.
    useEffect(() => {
        if (!open) {
            setDays(null);
            return;
        }
        const onKey = (e: KeyboardEvent) => {
            if (e.key !== "Escape" || busy) return;
            if (document.querySelector("[data-floating], [role='alertdialog']")) return;
            onClose();
        };
        window.addEventListener("keydown", onKey);
        return () => window.removeEventListener("keydown", onKey);
    }, [open, busy, onClose]);
    const baseOverMax = volume === "manual" && base > max;
    const sendingDays = !allowFollow && days === 0 ? null : days;

    const start = async () => {
        if (busy || ownershipPending || n === 0) return;
        if (customize && baseOverMax) {
            toast.error("Starting volume can't exceed the maximum.");
            return;
        }
        setBusy(true);
        const scope = cloudLinkScope(queryClient);
        const patch: Partial<Inbox> = {
            ...(volume === "auto"
                ? { warmup_volume_mode: "auto" as const }
                : { warmup_volume_mode: "manual" as const, warmup_base: base, warmup_increase: increase, warmup_max: max }),
            warmup_reply_rate: replyRate,
            warmup_start_time: startTime,
            warmup_end_time: endTime,
            ...(sendingDays !== null && { warmup_days: sendingDays }),
            warmup_placement: placement,
            warmup_folder: folder.trim(),
        };
        // Apply settings (if customizing) then start, per mailbox. allSettled so
        // one failure doesn't abort the rest.
        const results = await Promise.allSettled(
            ids.map(async (id) => {
                if (customize) await updateEmail(id, patch);
                await warmupLifecycle(id, "start");
            }),
        );
        const started = ids.filter((_, index) => results[index].status === "fulfilled");
        const failed = n - started.length;
        await queryClient.invalidateQueries({ queryKey: ["emails"] });
        await invalidateWarmupReports(queryClient, scope);
        setBusy(false);
        if (failed > 0) {
            toast.error(`${failed} of ${n} mailbox${n > 1 ? "es" : ""} couldn't start`);
        } else {
            toast.success(`Warmup started for ${n} mailbox${n > 1 ? "es" : ""}`);
        }
        onComplete(started);
        onClose();
    };

    return (
        <AnimatePresence>
            {open && (
                <>
                    <motion.div
                        initial={{ opacity: 0 }}
                        animate={{ opacity: 1 }}
                        exit={{ opacity: 0 }}
                        transition={{ duration: 0.18 }}
                        className="fixed inset-0 z-50 bg-slate-900/40"
                        onClick={busy ? undefined : onClose}
                    />
                    <div className="fixed inset-0 z-50 flex items-center justify-center p-4 pointer-events-none">
                        <motion.div
                            role="dialog"
                            aria-modal="true"
                            aria-label="Start warmup"
                            initial={{ opacity: 0, scale: 0.97, y: 8 }}
                            animate={{ opacity: 1, scale: 1, y: 0 }}
                            exit={{ opacity: 0, scale: 0.97, y: 8 }}
                            transition={{ duration: 0.2 }}
                            className="pointer-events-auto flex w-full max-w-[620px] max-h-[calc(100dvh-2rem)] flex-col overflow-hidden rounded-lg border border-slate-200 bg-white shadow-[0_24px_60px_-12px_rgba(15,23,42,0.35)]"
                        >
                            {/* Header */}
                            <div className="shrink-0 px-5 py-3.5 flex items-center gap-3 border-b border-slate-200">
                                <div className="w-9 h-9 rounded-lg bg-orange-50 text-orange-600 flex items-center justify-center shrink-0">
                                    <FlameIcon className="w-4 h-4" />
                                </div>
                                <div className="min-w-0 flex-1">
                                    <div className="text-[14px] font-medium text-slate-900 leading-tight">Start warmup</div>
                                    <div className="mt-0.5 text-[12px] text-slate-500">{mailboxes} selected.</div>
                                </div>
                                <button
                                    onClick={onClose}
                                    disabled={busy}
                                    aria-label="Close"
                                    className="w-7 h-7 rounded-md flex items-center justify-center text-slate-400 hover:text-slate-900 hover:bg-slate-100 transition-colors disabled:opacity-50"
                                >
                                    <XIcon className="w-4 h-4" />
                                </button>
                            </div>

                            {/* Body */}
                            <fieldset disabled={busy || ownershipPending} className="flex-1 min-h-0 min-w-0 overflow-y-auto">
                                {ownershipPending && (
                                    <p role="status" className="mx-5 mt-4 rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-[11.5px] text-amber-800 leading-relaxed">
                                        Waiting for mailbox ownership to be confirmed.
                                    </p>
                                )}

                                <div className="px-5 py-4">
                                    <p className="mb-3 text-[11.5px] leading-relaxed text-slate-600">
                                        Starting from Off enables automated diagnostic sends, replies and receiving. {MANAGED_RECEIVING_NOTICE}
                                    </p>
                                    <SettingRow
                                        title="Use the same settings for every mailbox"
                                        description={customize
                                            ? "The settings below replace each selected mailbox's own warmup settings."
                                            : "Each mailbox starts with the warmup settings it already has."}
                                        control={<Toggle value={customize} onChange={setCustomize} ariaLabel="Use the same settings for every mailbox" />}
                                    />
                                </div>

                                <AnimatePresence initial={false}>
                                    {customize && (
                                        <motion.div
                                            key="settings"
                                            initial={{ height: 0, opacity: 0 }}
                                            animate={{ height: "auto", opacity: 1 }}
                                            exit={{ height: 0, opacity: 0 }}
                                            transition={{ duration: 0.2 }}
                                            className="overflow-hidden"
                                        >
                                            <Section title="Volume" description="How much warmup each mailbox sends a day.">
                                                <OptionSelect<"auto" | "manual">
                                                    aria-label="Warmup volume"
                                                    cols={2}
                                                    value={volume}
                                                    onChange={setVolume}
                                                    options={[
                                                        { value: "auto", label: "Automatic", hint: "Recommended. Warmbly sets the ramp and makes room for live campaigns." },
                                                        { value: "manual", label: "Manual", hint: "Your start, daily increase and maximum apply exactly." },
                                                    ]}
                                                />
                                                <AnimatePresence initial={false}>
                                                    {volume === "manual" && (
                                                        <motion.div
                                                            key="ramp"
                                                            initial={{ height: 0, opacity: 0 }}
                                                            animate={{ height: "auto", opacity: 1 }}
                                                            exit={{ height: 0, opacity: 0 }}
                                                            transition={{ duration: 0.18 }}
                                                            className="overflow-hidden"
                                                        >
                                                            <div className="mt-2.5 rounded-md border border-slate-200 bg-slate-50/70 p-3">
                                                                <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
                                                                    <div>
                                                                        <Label>Start</Label>
                                                                        <NumberInput value={base} min={1} max={100} onChange={setBase} suffix="/day" />
                                                                    </div>
                                                                    <div>
                                                                        <Label>Daily increase</Label>
                                                                        <NumberInput value={increase} min={0} max={100} onChange={setIncrease} suffix="/day" />
                                                                    </div>
                                                                    <div>
                                                                        <Label>Maximum</Label>
                                                                        <NumberInput value={max} min={1} max={100} onChange={setMax} suffix="/day" />
                                                                    </div>
                                                                </div>
                                                                {baseOverMax && (
                                                                    <p className="mt-2 text-[11px] text-rose-600">
                                                                        Starting volume can't exceed the maximum.
                                                                    </p>
                                                                )}
                                                            </div>
                                                        </motion.div>
                                                    )}
                                                </AnimatePresence>
                                                <div className="mt-4">
                                                    <SettingRow
                                                        title="Reply rate"
                                                        description="Share of each mailbox's warmup sends that are replies. Anything below 50% aims at 50%. 0% turns replies off."
                                                        control={<NumberInput value={replyRate} min={0} max={100} onChange={setReplyRate} suffix="%" className="w-24" />}
                                                    />
                                                </div>
                                            </Section>

                                            <Section title="Schedule" description="When warmup mail goes out, in each mailbox's timezone.">
                                                <Label>Sending hours</Label>
                                                <div className="flex items-center gap-2">
                                                    <TimeSelect value={startTime} onChange={setStartTime} className="w-[150px]" />
                                                    <span className="text-[12px] text-slate-400">to</span>
                                                    <TimeSelect value={endTime} onChange={setEndTime} className="w-[150px]" />
                                                </div>
                                                <div className="mt-4">
                                                    <Label>Sending days</Label>
                                                    <WarmupDaysPicker value={sendingDays} onChange={setDays} onKeep={() => setDays(null)} allowFollow={allowFollow} />
                                                    {!allowFollow && <p className="text-[11px] text-slate-500 mt-1.5">Cloud-linked mailboxes need explicit sending days.</p>}
                                                </div>
                                            </Section>

                                            <Section title="In the mailbox" description="Where received and sent warmup mail is filed.">
                                                <OptionSelect<"folder" | "inbox" | "archive">
                                                    aria-label="Warmup filing"
                                                    cols={3}
                                                    value={placement}
                                                    onChange={setPlacement}
                                                    options={[
                                                        { value: "folder", label: "Its own folder" },
                                                        { value: "inbox", label: "Leave it in the inbox" },
                                                        { value: "archive", label: "Archive it" },
                                                    ]}
                                                />
                                                <p className="mt-2 text-[11.5px] text-slate-500 leading-relaxed">{FILING_HINT[placement]}</p>
                                                {placement === "folder" && (
                                                    <div className="mt-3">
                                                        <Label>Folder name</Label>
                                                        <TextInput
                                                            value={folder}
                                                            placeholder="Warmbly"
                                                            maxLength={64}
                                                            onChange={(v) => setFolder(v.replace(/[/\\.%*"]/g, ""))}
                                                            className="w-full h-9 max-w-[320px]"
                                                        />
                                                    </div>
                                                )}
                                            </Section>
                                        </motion.div>
                                    )}
                                </AnimatePresence>

                                <p className="flex items-start gap-2 border-t border-slate-100 px-5 py-3.5 text-[11.5px] text-slate-500 leading-relaxed">
                                    <InfoIcon className="w-3.5 h-3.5 shrink-0 mt-0.5 text-slate-400" />
                                    <span>
                                        Starting authorizes disclosed automated sending; Off mailboxes also enable receiving tests. This is not organic engagement or a proven reputation benefit.
                                    </span>
                                </p>
                            </fieldset>

                            {/* Footer */}
                            <div className="shrink-0 px-5 py-3 flex items-center justify-end gap-2 border-t border-slate-200 bg-slate-50/60">
                                <button
                                    onClick={onClose}
                                    disabled={busy}
                                    className="h-8 px-3 rounded-md border border-slate-200 bg-white hover:border-slate-300 text-[12px] text-slate-700 hover:text-slate-900 transition-colors disabled:opacity-50"
                                >
                                    Cancel
                                </button>
                                <button
                                    onClick={start}
                                    disabled={busy || ownershipPending || n === 0}
                                    className="h-8 px-3.5 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                                >
                                    {busy && <Loading className="!w-3.5 h-3.5 text-white" />}
                                    Start warmup
                                </button>
                            </div>
                        </motion.div>
                    </div>
                </>
            )}
        </AnimatePresence>
    );
}

const FILING_HINT: Record<"folder" | "inbox" | "archive", string> = {
    folder: "Everything warmup lands in one folder you can open, search and ignore.",
    inbox: "Warmup mail stays where the provider put it. Mail that landed in spam is still rescued.",
    archive: "Out of the inbox with no folder of its own. Findable by search only.",
};

function Section({ title, description, children }: { title: string; description: string; children: React.ReactNode }) {
    return (
        <section className="border-t border-slate-100 px-5 py-4">
            <h3 className="text-[12.5px] font-medium text-slate-900">{title}</h3>
            <p className="mt-0.5 mb-3 text-[11px] text-slate-500 leading-relaxed">{description}</p>
            {children}
        </section>
    );
}
