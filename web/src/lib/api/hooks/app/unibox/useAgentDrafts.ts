import { useQuery } from "@tanstack/react-query";
import { listAgentDrafts } from "@/lib/api/client/app/unibox/agentDrafts";

// useAgentDrafts fetches the org's pending inbox-agent drafts. The realtime
// AI_DRAFT_READY event invalidates ["unibox", "agent-drafts"] so the list stays
// live as the agent drafts on new replies.
export default function useAgentDrafts(threadId: string) {
    return useQuery({
        queryKey: ["unibox", "agent-drafts", threadId],
        queryFn: ({ signal }) => listAgentDrafts(threadId, signal),
        staleTime: 15_000,
        refetchInterval: ({ state }) => state.data?.data?.some((d) => d.automatic_reply && d.status === "pending") ? 5_000 : false,
        refetchOnWindowFocus: true,
    })
}
