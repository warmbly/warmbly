import { useQuery } from "@tanstack/react-query";
import Request from "@/lib/api/client/Request";
import type { SenderAllocation, SenderDay } from "@/lib/api/models/app/campaigns/SenderCapacity";

type CapacityQuery = { account_id: string } | ({ campaign_id: string } & Partial<SenderAllocation>);

export default function useSenderCapacity(params: CapacityQuery) {
    return useQuery({
        queryKey: ["campaigns", "sender-capacity", params],
        queryFn: ({ signal }) => Request<{ senders: SenderDay[] | null }>({
            method: "GET",
            url: "/campaigns/sender-capacity",
            params,
            authorization: true,
            preserveJson: true,
            signal,
        }),
        refetchInterval: 60_000,
        refetchOnWindowFocus: true,
    });
}
