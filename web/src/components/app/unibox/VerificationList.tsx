import { useInfiniteQuery } from "@tanstack/react-query";
import { PanelLeftIcon, RefreshCwIcon } from "lucide-react";
import { verificationsQuery } from "@/lib/api/hooks/app/unibox/verifications";
import { MessageBubble } from "./MessageBubble";

export function VerificationList({ onOpenScopeSheet }: { onOpenScopeSheet: () => void }) {
    const query = useInfiniteQuery(verificationsQuery);
    const messages = query.data?.pages.flatMap((page) => page.data) ?? [];
    return (
        <section className="flex-1 min-w-0 flex flex-col overflow-hidden" aria-label="Sender verifications">
            <div className="h-11 shrink-0 border-b border-slate-200 flex items-center gap-2 px-3">
                <button type="button" className="lg:hidden p-1" onClick={onOpenScopeSheet} aria-label="Switch view">
                    <PanelLeftIcon className="size-4" />
                </button>
                <h1 className="text-[13.5px] font-semibold text-slate-900">Verify sender</h1>
                <span className="text-xs text-slate-500">Oldest first</span>
                <button type="button" className="ml-auto p-1 text-slate-500 hover:text-slate-900"
                    aria-label="Refresh" disabled={query.isFetching} onClick={() => query.refetch()}>
                    <RefreshCwIcon className="size-4" />
                </button>
            </div>
            <div className="min-h-0 overflow-y-auto divide-y divide-slate-200 text-[12.5px]">
                {query.isPending && <p className="p-5 text-slate-500" role="status">Loading requests…</p>}
                {query.isError && <p className="p-5 text-rose-700" role="alert">Could not load requests. Refresh to reload the list.</p>}
                {query.isSuccess && !messages.length && <p className="p-5 text-slate-500">No pending sender verifications.</p>}
                {messages.map((row) => (
                    <div key={row.id}>
                        <h2 className="truncate px-4 pt-3 font-medium text-slate-900">{row.subject || "(No subject)"}</h2>
                        <MessageBubble email={{
                            id: row.id, from: row.from_addr[0] ?? "", to: row.to_addr[0] ?? "",
                            recipients: row.to_addr, date: row.internal_date, subject: row.subject,
                            is_seen: row.seen, account_id: row.email_id, thread_id: row.thread_id, snippet: row.snippet,
                        }} />
                    </div>
                ))}
                {query.hasNextPage && (
                    <button type="button" className="w-full py-3 font-medium text-sky-700 hover:bg-sky-50"
                        disabled={query.isFetching} onClick={() => query.fetchNextPage()}>
                        {query.isFetchingNextPage ? "Loading…" : "Load more"}
                    </button>
                )}
            </div>
        </section>
    );
}
