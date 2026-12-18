import { useQuery } from "@tanstack/react-query";
import EmailBody from "@/components/app/unibox/EmailBody";
import getContactEmail, { type SentCopy } from "@/lib/api/client/app/contacts/getContactEmail";
import type { AppError } from "@/lib/api/client/normalizeError";

interface SentEmailProps {
    contactId: string;
    taskId: string;
    accountId?: string | null;
}

export default function SentEmail({ contactId, taskId, accountId }: SentEmailProps) {
    const { data, error, isFetching, refetch } = useQuery<SentCopy, AppError>({
        queryKey: ["unibox", "sent-copy", accountId, contactId, taskId],
        queryFn: ({ signal }) => getContactEmail(contactId, taskId, signal),
        retry: false,
        gcTime: 0,
    });

    const retry = (
        <button
            type="button"
            className="ml-1 font-medium text-sky-700 hover:underline disabled:opacity-60"
            disabled={isFetching}
            onClick={() => void refetch()}
        >
            {isFetching ? "Checking…" : "Try again"}
        </button>
    );

    if (error?.status === 403) return <p role="status">Inbox access is required to view the sent email.</p>;
    if (error) {
        return (
            <p role="status">
                {error.status === 404
                    ? "The Sent copy hasn’t synced or is no longer available."
                    : "Couldn’t load the sent email."}
                {retry}
            </p>
        );
    }
    if (!data) return <p role="status">Loading sent email…</p>;

    return (
        <section aria-label="Sent email" className="rounded-md border border-slate-200 bg-white">
            <div className="border-b border-slate-100 px-3 py-2 wrap-anywhere">
                <h3 className="mb-1 text-[13px] font-medium text-slate-900">{data.subject || "(No subject)"}</h3>
                {!!data.from?.length && <div>From <span className="text-slate-700">{data.from.join(", ")}</span></div>}
                {!!data.to?.length && <div>To <span className="text-slate-700">{data.to.join(", ")}</span></div>}
                {!!data.cc?.length && <div>Cc <span className="text-slate-700">{data.cc.join(", ")}</span></div>}
                {!!data.bcc?.length && <div>Bcc <span className="text-slate-700">{data.bcc.join(", ")}</span></div>}
            </div>
            <div className="p-3">
                {data.body_truncated && (
                    <p role="status" className="mb-2 text-amber-700">
                        {data.body_plain ? "Only a preview is available. " : ""}The full message couldn’t be loaded.
                        {retry}
                    </p>
                )}
                {(!data.body_truncated || data.body_html || data.body_plain) && (
                    <EmailBody html={data.body_html} plain={data.body_plain} readOnly />
                )}
            </div>
            <p className="border-t border-slate-100 px-3 py-1.5 text-[11px]">
                Links and remote images are disabled in this copy.
            </p>
        </section>
    );
}
