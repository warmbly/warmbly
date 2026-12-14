import { infiniteQueryOptions, useMutation, useQueryClient } from "@tanstack/react-query";
import toast from "react-hot-toast/headless";
import Request from "@/lib/api/client/Request";
import type { UniboxListRow } from "@/lib/api/client/app/unibox/searchIncoming";

interface VerificationPage {
    data: UniboxListRow[];
    pagination: { has_more: boolean; next_cursor: string | null };
}

export const verificationsQuery = infiniteQueryOptions({
    queryKey: ["unibox", "verifications"],
    initialPageParam: "",
    queryFn: ({ pageParam, signal }) =>
        Request<VerificationPage>({
            method: "GET",
            url: "/unibox/verifications",
            params: pageParam ? { cursor: pageParam } : undefined,
            authorization: true,
            signal,
        }),
    getNextPageParam: ({ pagination }) => pagination.has_more ? pagination.next_cursor : undefined,
});

export function useResolveVerification(id: string) {
    const client = useQueryClient();
    return useMutation({
        mutationFn: () => Request<void>({
            method: "POST",
            url: `/unibox/verifications/${encodeURIComponent(id)}/resolve`,
            authorization: true,
        }),
        onSuccess: async () => {
            toast.success("Verification marked as resolved");
            await Promise.all([
                client.invalidateQueries({ queryKey: verificationsQuery.queryKey }),
                client.invalidateQueries({ queryKey: ["unibox", "overview"] }),
                client.invalidateQueries({ queryKey: ["unibox", "email", id] }),
                client.invalidateQueries({ queryKey: ["contacts"] }),
                client.invalidateQueries({ queryKey: ["campaigns"] }),
            ]);
        },
        onError: () => toast.error("Could not resolve this request"),
    });
}
