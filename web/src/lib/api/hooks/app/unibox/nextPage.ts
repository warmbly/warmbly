// The page after the loaded ones, read before it is needed.
//
// Filing every loaded row leaves nothing on screen until the server has stored
// it and the list is re-read. The following page is therefore read while the
// selection is being made, and joins the list as the filed rows leave it.

import { queryOptions, type InfiniteData } from "@tanstack/react-query";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { searchPage } from "./filings";

export const PAGE_SIZE = 50;
/** Fewer rows than this left on a list can show its end, so the next page joins it. */
export const REFILL_BELOW = 20;

export type SearchPage = Awaited<ReturnType<typeof searchPage>>;
export type SearchData = InfiniteData<SearchPage, string | null>;

export const nextPageQuery = (params: UniboxSearchParams, cursor: string | null) =>
    queryOptions({
        queryKey: ["unibox", "next-page", params, cursor] as const,
        queryFn: ({ signal }) => searchPage({ ...params, cursor: cursor ?? undefined, limit: PAGE_SIZE }, signal),
        staleTime: 30_000,
        gcTime: 60_000,
        retry: false,
    });

/** Where the list continues, or null when everything is loaded. */
export function nextCursor(data: SearchData | undefined): string | null {
    const last = data?.pages.at(-1)?.pagination;
    return last?.has_more ? last.next_cursor : null;
}

export const rowCount = (data: SearchData) => data.pages.reduce((n, p) => n + (p.data?.length ?? 0), 0);

/**
 * Adds the page read from `cursor`, unless the list has moved on since. Pages
 * left empty go, so filing one screenful after another does not grow the list.
 */
export function appendPage(data: SearchData | undefined, cursor: string, page: SearchPage): SearchData | undefined {
    if (!data || nextCursor(data) !== cursor) return data;
    const key = (r: SearchPage["data"][number]) => r.thread_id || r.id;
    const held = new Set(data.pages.flatMap((p) => (p.data ?? []).filter((r) => r != null).map(key)));
    const rows = (page.data ?? []).filter((r) => r != null && !held.has(key(r)));
    const kept = data.pages.flatMap((p, i) => (p.data?.length ? [{ page: p, param: data.pageParams[i] }] : []));
    const all = [...kept, { page: { ...page, data: rows }, param: cursor }];
    // A re-read starts from the first param, which is always the top of the list.
    return { pages: all.map((p) => p.page), pageParams: all.map((p, i) => (i === 0 ? null : p.param)) };
}
