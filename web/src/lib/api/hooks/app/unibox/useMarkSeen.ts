import { useMutation, useQueryClient, type InfiniteData } from "@tanstack/react-query";
import markSeen from "@/lib/api/client/app/unibox/markSeen";
import type { UniboxListRow } from "@/lib/api/client/app/unibox/searchIncoming";
import type UniboxThread from "@/lib/api/models/app/unibox/UniboxThread";
import { PAGE_SIZE } from "./nextPage";
import { isSearchRefreshing } from "./refreshListHead";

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
        // Keep a later explicit unread behind the reader's writes, even after it unmounts.
        scope: { id: "unibox-seen" },
        mutationFn: ({ ids, folder, seen, threadIds }: MarkSeenInput) =>
            markSeen({ ids, threadIds, folder, seen }),
        // Patch stable lists in place so opening a thread keeps the reader's scroll position.
        onMutate: async ({ ids, threadIds, loadedThread, seen = true, folder }) => {
            if (folder || (!threadIds?.length && !ids?.length)) return;
            const idSet = new Set(ids ?? []);
            const affected = loadedThread ? [loadedThread.id] : threadIds ?? [];
            // Rows with no thread id of their own are keyed by message id, the
            // same fallback the list and the server collapse on.
            const threadSet = new Set(affected);
            // Which message turns unread is the server's call; onSuccess re-reads.
            if (seen) {
                queryClient.setQueriesData<InfiniteData<UniboxThread>>(
                    {
                        queryKey: ["unibox", "thread"],
                        predicate: (query) => threadSet.has(String(query.queryKey[2])),
                    },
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
            if (loadedThread) {
                // A concurrent refresh may contain newer mail outside the submitted IDs.
                if (
                    !loadedThread.complete ||
                    isSearchRefreshing(queryClient) ||
                    queryClient.isFetching({ queryKey: ["unibox", "thread", loadedThread.id] })
                ) {
                    return { refreshSearch: true };
                }
            } else {
                // Explicit conversation actions cover every message. Leave initial loads running.
                await queryClient.cancelQueries({
                    queryKey: ["unibox", "search"],
                    predicate: (query) => query.state.data !== undefined,
                });
            }
            const matches = (row: UniboxListRow) =>
                idSet.has(row.id) || (threadSet.has(row.thread_id || row.id) && (!loadedThread || row.seen));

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
        onSuccess: (_data, { folder, loadedThread, threadIds, seen = true }, context) => {
            // Reading a message reads its reply notification server side.
            if (seen) queryClient.invalidateQueries({ queryKey: ["notifications", "feed"] });
            // A folder sweep touches rows we have no ids for, and unread skips
            // sent copies a row may be showing, so both re-read the lists.
            if (folder) queryClient.invalidateQueries({ queryKey: ["unibox"] });
            else if (!seen) {
                // Message bodies are immutable and older servers mark them read on GET.
                queryClient.invalidateQueries({
                    queryKey: ["unibox"],
                    predicate: (query) => query.queryKey[1] !== "email",
                });
            } else {
                // Refresh Read now, but keep the open Unread list still until the next visit.
                // A page read while a large selection went through still holds unread rows.
                const bulk = (threadIds?.length ?? 0) > PAGE_SIZE;
                if (bulk || context?.refreshSearch || (loadedThread && isSearchRefreshing(queryClient))) {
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
