import { useQuery } from "@tanstack/react-query";
import getEmail from "@/lib/api/client/app/unibox/getEmail";

// Message bodies live in object storage and are fetched per message, so a
// thread only pays for the messages the reader actually opens. Bodies never
// change once synced, hence the long staleTime.
export default function useUniboxEmail(id: string, enabled = true, replyHistory = false) {
    return useQuery({
        queryKey: replyHistory ? ["unibox", "email", id, "reply-history"] : ["unibox", "email", id],
        queryFn: ({ signal }) => getEmail(id, signal, replyHistory),
        enabled: !!id && enabled,
        staleTime: (query) => query.state.data?.body_truncated || replyHistory ? 0 : 5 * 60 * 1000,
        ...(replyHistory ? { refetchOnWindowFocus: false, retry: false } : {}),
    })
}
