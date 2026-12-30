import { useQuery } from "@tanstack/react-query";
import getThreadIds from "@/lib/api/client/app/unibox/getThreadIds";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { filedSince } from "./filings";

/** The most conversations one selection holds. */
const MAX_SELECTED = 10_000;

/** Every conversation the given lists hold together, in their order, not only the loaded pages. */
export default function useThreadIds(lists: UniboxSearchParams[]) {
    return useQuery({
        queryKey: ["unibox", "thread-ids", lists],
        queryFn: async ({ signal }) => {
            const parts = await Promise.all(
                lists.map(async (params) => {
                    const startedAt = Date.now();
                    const { data, pagination } = await getThreadIds(params, signal);
                    const filed = filedSince(params, startedAt);
                    return { ids: (data ?? []).filter((id) => !filed(id)), more: pagination.has_more };
                }),
            );
            const ids = [...new Set(parts.flatMap((p) => p.ids))];
            return {
                ids: ids.slice(0, MAX_SELECTED),
                /** The view holds more than one selection may. */
                capped: ids.length > MAX_SELECTED || parts.some((p) => p.more),
            };
        },
        // Bulk actions run on these ids, so an earlier selection's answer is never reused.
        staleTime: 0,
        gcTime: 0,
    });
}
