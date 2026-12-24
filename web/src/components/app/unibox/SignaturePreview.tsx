// The sending mailbox's signature under a reply or forward, drawn as the
// recipient gets it. A tall one scrolls in place, so the reply above it and the
// actions below it stay on screen.

import { Link } from "@tanstack/react-router";
import EmailBody from "./EmailBody";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import { signatureState } from "@/lib/email/signatureState";
import { tidyPlain } from "@/lib/email/signaturePlain";

export default function SignaturePreview({ mailbox, canEdit }: { mailbox: Inbox | undefined; canEdit: boolean }) {
    // Unknown until the mailbox has loaded, which is not the same as having none.
    if (!mailbox) return null;
    const state = signatureState(mailbox);
    const html = mailbox.signature_html ?? "";

    return (
        <section aria-label="Signature" className="shrink-0 mx-4 mb-2 min-w-0">
            <div className="flex items-center gap-2 border-t border-dashed border-slate-200 pt-1.5 text-[11px] text-slate-400">
                <span className="shrink-0 text-[10px] font-medium uppercase tracking-[0.14em]">Signature</span>
                <span className="min-w-0 truncate" title={mailbox.email}>
                    {state === "on"
                        ? "Added when sent"
                        : state === "off"
                          ? "Turned off for this mailbox, so none is added"
                          : "None on this mailbox yet"}
                </span>
                {canEdit && (
                    <Link
                        to="/app/emails"
                        search={{ mailbox: mailbox.id, tab: "settings" }}
                        className="ml-auto h-6 shrink-0 px-1.5 inline-flex items-center rounded text-[11.5px] font-medium text-sky-600 hover:bg-sky-50 hover:text-sky-700"
                    >
                        {state === "on" ? "Edit" : state === "off" ? "Turn on" : "Add"}
                    </Link>
                )}
            </div>
            {state === "on" && (
                <div className="mt-1 max-h-[min(12rem,25dvh)] overflow-y-auto">
                    {html.trim() ? (
                        <EmailBody html={html} />
                    ) : (
                        <p className="whitespace-pre-wrap text-[13px] leading-relaxed text-slate-700 wrap-anywhere">
                            {tidyPlain(mailbox.signature_plain ?? "")}
                        </p>
                    )}
                </div>
            )}
        </section>
    );
}
