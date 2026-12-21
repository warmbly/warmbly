import { useQuery } from "@tanstack/react-query";
import getEmail, { getReplyHistory } from "@/lib/api/client/app/unibox/getEmail";

// Message bodies live in object storage and are fetched per message, so a
// thread only pays for the messages the reader actually opens. Bodies never
// change once synced, hence the long staleTime.
export default function useUniboxEmail(id: string, enabled = true) {
    return useQuery({
        queryKey: ["unibox", "email", id],
        queryFn: ({ signal }) => getEmail(id, signal),
        enabled: !!id && enabled,
        staleTime: (query) => query.state.data?.body_truncated ? 0 : 5 * 60 * 1000,
    })
}

export function useReplyHistory(id: string, enabled: boolean) {
    return useQuery({
        queryKey: ["unibox", "email", id, "reply-history"],
        queryFn: ({ signal }) => getReplyHistory(id, signal),
        enabled: !!id && enabled,
        staleTime: 0,
        refetchOnWindowFocus: false,
        retry: false,
    })
}
