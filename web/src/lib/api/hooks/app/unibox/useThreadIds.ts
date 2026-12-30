import { useQuery } from "@tanstack/react-query";
import getThreadIds from "@/lib/api/client/app/unibox/getThreadIds";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { filedSince } from "./filings";

/** The most conversations one selection holds. */
export const MAX_SELECTED = 10_000;

/** Every conversation the given lists hold together, in their order, not only the loaded pages. */
export default function useThreadIds(lists: UniboxSearchParams[]) {
    return useQuery({
        queryKey: ["unibox", "thread-ids", lists],
        queryFn: async ({ signal }) => {
            const startedAt = Date.now();
            const parts = await Promise.all(lists.map((params) => getThreadIds(params, signal)));
            // Checked once every list has answered: a conversation can be filed between two answers.
            const current = parts.flatMap(({ data }, i) => {
                const filed = filedSince(lists[i], startedAt);
                return (data ?? []).filter((id) => !filed(id));
            });
            const ids = [...new Set(current)];
            return {
                ids: ids.slice(0, MAX_SELECTED),
                /** The view holds more than one selection may. */
                capped: ids.length > MAX_SELECTED || parts.some((p) => p.pagination.has_more),
            };
        },
        // Bulk actions run on these ids, so an earlier selection's answer is never reused.
        staleTime: 0,
        gcTime: 0,
    });
}
