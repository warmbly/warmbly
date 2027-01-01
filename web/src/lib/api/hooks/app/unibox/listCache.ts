// In-place edits to every loaded conversation list.
//
// A filed or snoozed conversation should leave the list the moment the user
// acts, not when the refetch lands. The row is removed here from every cached
// ["unibox","search"] list it really leaves; the caller still invalidates
// afterwards so counts and ordering resync, and re-reads on error, which is the
// rollback.

import type { QueryClient } from "@tanstack/react-query";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { markRowExit, type RowExitKind } from "@/lib/unibox/rowMotion";
import { beginFiling, dropFiled, leavesList, type FilingHandle } from "./filings";
import { appendPage, nextCursor, nextPageQuery, REFILL_BELOW, rowCount, type SearchData } from "./nextPage";

/** Settle or abort the returned filing once the server has answered. */
export async function removeThreadsFromLists(
    queryClient: QueryClient,
    threadIds: string[],
    /** Where they go, which decides the lists they leave and the direction the rows slide out. */
    kind: RowExitKind,
): Promise<FilingHandle> {
    // Measured now, while the rows are still where the user clicked them.
    markRowExit(threadIds, kind);
    const filing = beginFiling(threadIds, kind);
    // A refetch already in flight would put the row back. Only refetches are
    // cancelled: a first load left without data has nothing queued to retry.
    await queryClient.cancelQueries({
        queryKey: ["unibox", "search"],
        predicate: (query) => query.state.data !== undefined,
    });
    const gone = new Set(threadIds);
    let open = true;
    const lists = queryClient.getQueryCache().findAll({
        queryKey: ["unibox", "search"],
        predicate: (query) => leavesList(query.queryKey[2] as UniboxSearchParams, kind),
    });
    for (const list of lists) {
        const { queryKey } = list;
        const old = list.state.data as SearchData | undefined;
        if (!old) continue;
        let next: SearchData | undefined = {
            ...old,
            pages: old.pages.map((page) => ({
                ...page,
                data: (page.data ?? []).filter((row) => !gone.has(row.thread_id || row.id)),
            })),
        };
        const cursor = nextCursor(next);
        const refill = cursor && rowCount(next) < REFILL_BELOW && rowCount(next) < rowCount(old);
        if (refill) {
            const params = queryKey[2] as UniboxSearchParams;
            const ahead = nextPageQuery(params, cursor);
            const state = queryClient.getQueryState(ahead.queryKey);
            if (state?.data && !state.isInvalidated) {
                next = appendPage(next, cursor, dropFiled(state.data, params, state.dataUpdatedAt));
            } else if (list.isActive()) {
                // Not read yet: it joins when it lands, unless the re-read after the write got there first.
                queryClient.fetchQuery(ahead).then(
                    (page) => {
                        if (open) queryClient.setQueryData<SearchData>(queryKey, (now) => appendPage(now, cursor, page));
                    },
                    () => {},
                );
            }
        }
        queryClient.setQueryData<SearchData>(queryKey, next);
    }
    return {
        settle: () => {
            open = false;
            filing.settle();
        },
        abort: () => {
            open = false;
            filing.abort();
        },
    };
}
