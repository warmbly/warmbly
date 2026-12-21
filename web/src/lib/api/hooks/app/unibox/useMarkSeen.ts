import { useMutation, useQueryClient, type InfiniteData } from "@tanstack/react-query";
import markSeen from "@/lib/api/client/app/unibox/markSeen";
import type { UniboxListRow } from "@/lib/api/client/app/unibox/searchIncoming";
import type UniboxThread from "@/lib/api/models/app/unibox/UniboxThread";

interface SearchPage {
    data: UniboxListRow[];
    pagination: { has_more: boolean; next_cursor: string | null };
}

interface MarkSeenInput {
    ids?: string[];
    /** Cache metadata only. Opening a conversation marks just the loaded message IDs. */
    loadedThread?: { id: string; complete: boolean };
    folder?: string;
    seen?: boolean;
    /**
     * Conversations to flip. The open list is patched in place. Read covers
     * every message in each; unread only the newest received one, which the
     * server picks, so the lists and threads are re-read once it answers.
     */
    threadIds?: string[];
}

export default function useMarkSeen() {
    const queryClient = useQueryClient();

    return useMutation({
        mutationFn: ({ ids, folder, seen, threadIds }: MarkSeenInput) =>
            markSeen({ ids, threadIds, folder, seen }),
        // Reading a thread must not move the list the user is reading from.
        // Refetching every loaded page of ["unibox","search"] would re-order
        // rows around whatever arrived since, so the read/unread flip is
        // written straight into the cache instead; only the counters, which no
        // pointer is aimed at, are refetched.
        onMutate: async ({ ids, threadIds, loadedThread, seen = true, folder }) => {
            if (folder || (!threadIds?.length && !ids?.length)) return;
            const idSet = new Set(ids ?? []);
            const affected = loadedThread ? [loadedThread.id] : threadIds ?? [];
            // Which message turns unread is the server's call; onSuccess re-reads.
            for (const threadId of seen ? affected : []) {
                queryClient.setQueriesData<InfiniteData<UniboxThread>>(
                    { queryKey: ["unibox", "thread", threadId] },
                    (old) => !old?.pages ? old : ({
                        ...old,
                        pages: old.pages.map((page) => ({
                            ...page,
                            data: page.data.map((m) =>
                                m.seen || (loadedThread && !idSet.has(m.id)) ? m : { ...m, seen },
                            ),
                        })),
                    }),
                );
            }
            // Only a complete page set can tell us the row no longer has unread mail.
            if (loadedThread && !loadedThread.complete) return;
            // A refetch already in flight would land on top of the patch below
            // and put the row back to unread. Only refetches: cancelling a
            // first load would leave that list with no data and nothing queued
            // to fetch it again.
            await queryClient.cancelQueries({
                queryKey: ["unibox", "search"],
                predicate: (query) => query.state.data !== undefined,
            });
            // Rows with no thread id of their own are keyed by message id, the
            // same fallback the list and the server collapse on.
            const threadSet = new Set(affected);
            const matches = (row: { id: string; thread_id?: string }) =>
                threadSet.has(row.thread_id || row.id) || idSet.has(row.id);

            queryClient.setQueriesData<InfiniteData<SearchPage>>(
                { queryKey: ["unibox", "search"] },
                (old) =>
                    !old
                        ? old
                        : {
                              ...old,
                              pages: old.pages.map((page) => ({
                                  ...page,
                                  data: (page.data ?? []).map((row) =>
                                      matches(row) && row.has_unread === seen
                                          ? { ...row, has_unread: !seen, seen }
                                          : row,
                                  ),
                              })),
                          },
            );
        },
        // A patch the server rejected has to come back off; re-reading the
        // lists is both the rollback and the resync.
        onError: () => {
            queryClient.invalidateQueries({ queryKey: ["unibox"] });
        },
        onSuccess: (_data, { folder, loadedThread, seen = true }) => {
            // Reading a message reads its reply notification server side.
            if (seen) queryClient.invalidateQueries({ queryKey: ["notifications", "feed"] });
            // A folder sweep touches rows we have no ids for, and unread skips
            // sent copies a row may be showing, so both re-read the lists.
            if (folder) queryClient.invalidateQueries({ queryKey: ["unibox"] });
            else if (!seen) {
                // A body GET marks the message read server-side.
                queryClient.invalidateQueries({
                    queryKey: ["unibox"],
                    predicate: (query) => query.queryKey[1] !== "email",
                });
            } else {
                // Refresh Read now, but keep the open Unread list still until the next visit.
                if (loadedThread && !loadedThread.complete) {
                    queryClient.invalidateQueries({ queryKey: ["unibox", "search", { unseen: undefined }] });
                }
                queryClient.invalidateQueries({ queryKey: ["unibox", "search", { unseen: false }] });
                queryClient.invalidateQueries({ queryKey: ["unibox", "search", { unseen: true }], refetchType: "none" });
                queryClient.invalidateQueries({ queryKey: ["unibox", "overview"] });
                queryClient.invalidateQueries({ queryKey: ["unibox", "unseen-count"] });
            }
        },
    });
}
