// The message a reply quotes, folded behind "•••" under the reply the way Gmail
// trims it. The server quotes the stored message on send, so this previews what
// goes out; removing it sends the reply on its own.

import React from "react";
import { AnimatePresence, motion } from "framer-motion";
import { MoreHorizontalIcon, XIcon } from "lucide-react";
import EmailBody from "./EmailBody";
import useUniboxEmail from "@/lib/api/hooks/app/unibox/useUniboxEmail";
import type UniboxEmail from "@/lib/api/models/app/unibox/UniboxEmail";

// "On Mon, Dec 21, 2026 at 12:06 AM Ana <ana@acme.com> wrote:", in the sending mailbox's clock, as sent.
function attribution(from: string, date: Date, timeZone: string): string {
    if (!Number.isFinite(date.getTime())) return `${from} wrote:`;
    const zone = (() => {
        try {
            new Intl.DateTimeFormat("en-US", { timeZone });
            return timeZone;
        } catch {
            return "UTC";
        }
    })();
    const day = date.toLocaleDateString("en-US", { weekday: "short", month: "short", day: "numeric", year: "numeric", timeZone: zone });
    const time = date.toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit", timeZone: zone });
    return `On ${day} at ${time} ${from} wrote:`;
}

export default function QuotedMessage({
    email,
    included,
    onIncludedChange,
    timeZone,
}: {
    email: UniboxEmail;
    included: boolean;
    onIncludedChange: (v: boolean) => void;
    /** The sending mailbox's clock, which the server writes the attribution in. */
    timeZone: string;
}) {
    const [open, setOpen] = React.useState(false);
    const detail = useUniboxEmail(email.id, open && included);
    const data = detail.data;

    if (!included) {
        return (
            <div className="mx-4 mb-2">
                <button
                    type="button"
                    onClick={() => onIncludedChange(true)}
                    className="min-h-7 text-[11.5px] text-slate-500 hover:text-sky-700 transition-colors"
                >
                    Include the original message
                </button>
            </div>
        );
    }

    const from = data?.from?.length ? data.from.join(", ") : email.from || "Someone";

    return (
        <div className="mx-4 mb-2">
            <button
                type="button"
                onClick={() => setOpen((v) => !v)}
                aria-expanded={open}
                aria-label={open ? "Hide trimmed content" : "Show trimmed content"}
                title={open ? "Hide trimmed content" : "Show trimmed content"}
                className="group -my-1.5 py-1.5 inline-flex items-center"
            >
                <span className="h-4 px-1.5 rounded bg-slate-100 group-hover:bg-slate-200 text-slate-500 group-hover:text-slate-700 inline-flex items-center transition-colors">
                    <MoreHorizontalIcon className="w-3.5 h-3.5" />
                </span>
            </button>

            <AnimatePresence initial={false}>
                {open && (
                    <motion.div
                        key="quoted"
                        initial={{ opacity: 0, height: 0 }}
                        animate={{ opacity: 1, height: "auto" }}
                        exit={{ opacity: 0, height: 0 }}
                        transition={{ duration: 0.18, ease: [0.16, 1, 0.3, 1] }}
                        className="overflow-hidden"
                    >
                        <div className="pt-2 flex items-start gap-2">
                            <p className="min-w-0 flex-1 text-[12px] text-slate-500 break-words">
                                {attribution(from, new Date(data?.date ?? email.date), timeZone)}
                            </p>
                            <button
                                type="button"
                                onClick={() => {
                                    setOpen(false);
                                    onIncludedChange(false);
                                }}
                                aria-label="Remove the quoted message"
                                title="Remove the quoted message"
                                className="size-7 -my-1 shrink-0 rounded inline-flex items-center justify-center text-slate-500 hover:text-slate-700 hover:bg-slate-100 transition-colors"
                            >
                                <XIcon className="w-3 h-3" />
                            </button>
                        </div>
                        <div className="mt-1 ml-1 pl-2.5 border-l-2 border-slate-200 max-h-64 overflow-y-auto">
                            {detail.isPending ? (
                                <div className="space-y-2 py-1" aria-busy aria-label="Loading message">
                                    <div className="h-2.5 w-[85%] rounded bg-slate-100 animate-pulse" />
                                    <div className="h-2.5 w-[60%] rounded bg-slate-100 animate-pulse" />
                                </div>
                            ) : detail.isError ? (
                                <p className="py-1 text-[11.5px] text-slate-500">
                                    Couldn't load the preview. The message is still quoted when you send.
                                </p>
                            ) : data?.body_truncated ? (
                                <p className="py-1 text-[11.5px] text-amber-700">
                                    Only a preview of this message is stored, so the reply goes out without the quote.
                                </p>
                            ) : (
                                <EmailBody html={data?.body_html} plain={data?.body_plain} blockRemote />
                            )}
                        </div>
                    </motion.div>
                )}
            </AnimatePresence>
        </div>
    );
}
