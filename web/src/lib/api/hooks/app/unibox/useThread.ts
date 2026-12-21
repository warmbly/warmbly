import { useQuery } from "@tanstack/react-query";
import getThread from "@/lib/api/client/app/unibox/getThread";

export default function useThread(threadId: string | null, emailId?: string) {
    return useQuery({
        queryKey: ["unibox", "thread", threadId, emailId ?? null],
        queryFn: async ({ signal }) => {
            // Pages are oldest first. Resolve the newest target before offering Reply or Forward.
            let page = await getThread(threadId!, { emailId, signal });
            if (!page.pagination?.has_more) return page;
            const messages = new Map(page.data.map((message) => [message.id, message]));
            const cursors = new Set<string>();
            while (page.pagination.has_more) {
                const cursor = page.pagination.next_cursor;
                if (!cursor || cursors.has(cursor)) throw new Error("Couldn’t load the rest of the conversation.");
                cursors.add(cursor);
                page = await getThread(threadId!, { emailId, cursor, signal });
                for (const message of page.data) messages.set(message.id, message);
            }
            return { data: [...messages.values()], pagination: page.pagination };
        },
        enabled: !!threadId,
        staleTime: 30_000,
    })
}
