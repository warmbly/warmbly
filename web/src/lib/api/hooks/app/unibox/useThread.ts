import { useInfiniteQuery, type InfiniteData } from "@tanstack/react-query";
import getThread from "@/lib/api/client/app/unibox/getThread";
import type UniboxThread from "@/lib/api/models/app/unibox/UniboxThread";

function loadedThread({ pages }: InfiniteData<UniboxThread>): UniboxThread {
    const last = pages[pages.length - 1];
    if (pages.length === 1) return last;
    const messages = new Map(pages.flatMap((page) => page.data.map((message) => [message.id, message] as const)));
    // A vanished cursor row can return an empty continuation. Retry from the beginning.
    const pagination = last.data.length ? last.pagination : { has_more: true, next_cursor: null };
    return { data: [...messages.values()], pagination };
}

export default function useThread(threadId: string | null, emailId?: string) {
    return useInfiniteQuery({
        queryKey: ["unibox", "thread", threadId, emailId ?? null],
        initialPageParam: null as string | null,
        queryFn: ({ pageParam, signal }) => getThread(threadId!, { emailId, cursor: pageParam ?? undefined, signal }),
        getNextPageParam: (last, _pages, _param, cursors) => {
            const cursor = last.pagination?.next_cursor;
            return last.pagination?.has_more && cursor && !cursors.includes(cursor) ? cursor : undefined;
        },
        select: loadedThread,
        enabled: !!threadId,
        staleTime: 30_000,
        // A new visit must not refetch and mark later pages read without a new request.
        gcTime: 0,
    });
}
