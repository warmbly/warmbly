import { useQuery } from "@tanstack/react-query";
import getThreadIds from "@/lib/api/client/app/unibox/getThreadIds";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";

/** Every conversation the given lists hold together, not only the loaded pages. */
export default function useThreadIds(lists: UniboxSearchParams[]) {
    return useQuery({
        queryKey: ["unibox", "thread-ids", lists],
        queryFn: async ({ signal }) => {
            const parts = await Promise.all(lists.map((p) => getThreadIds(p, signal)));
            return {
                ids: [...new Set(parts.flatMap((p) => p.data ?? []))],
                /** The view holds more than one request may name. */
                capped: parts.some((p) => p.pagination.has_more),
            };
        },
        // Asked for as a selection is being made, so it has to be current.
        staleTime: 0,
        gcTime: 60_000,
    });
}
