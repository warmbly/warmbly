// Infinite scroll over the inbox search endpoint.

import { useMemo } from "react";
import { infiniteQueryOptions, useInfiniteQuery } from "@tanstack/react-query";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { searchPage } from "./filings";
import { PAGE_SIZE, type SearchData, type SearchPage } from "./nextPage";

export const uniboxSearchQuery = (params: UniboxSearchParams, scopeKey: string) =>
    infiniteQueryOptions<
        SearchPage,
        Error,
        SearchData,
        ["unibox", "search", UniboxSearchParams, string],
        string | null
    >({
        queryKey: ["unibox", "search", params, scopeKey],
        queryFn: ({ pageParam, signal }) =>
            searchPage({ ...params, cursor: pageParam ?? undefined, limit: PAGE_SIZE }, signal),
        initialPageParam: null,
        getNextPageParam: (last) => (last.pagination.has_more ? last.pagination.next_cursor : undefined),
        staleTime: 30_000,
        // Held long enough that leaving the inbox and coming back restores every
        // page the user had loaded, which is what the remembered scroll offset
        // needs to land on (issue #396).
        gcTime: 30 * 60 * 1000,
    });

export default function useUniboxSearch(params: UniboxSearchParams, scopeKey: string, enabled = true) {
    const q = useInfiniteQuery({
        ...uniboxSearchQuery(params, scopeKey),
        // Keep filter results during loading only within the same view.
        placeholderData: (previousData, previousQuery) =>
            previousQuery?.queryKey[3] === scopeKey && previousQuery.queryKey[2].campaignId === params.campaignId
                ? previousData : undefined,
        enabled,
    });

    // Flatten + drop any null rows just in case the server returns a nil
    // slice (defensive — mirrors the contacts / campaigns hooks).
    const emails = useMemo(
        () => q.data?.pages
            .flatMap((p) => p.data ?? [])
            .filter((e): e is NonNullable<typeof e> => e != null) ?? [],
        [q.data],
    );

    return { ...q, emails };
}
