import { queryOptions, useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { getPremiumPool, previewPremiumPool, setPremiumPoolSize } from "@/lib/api/client/app/subscription/premiumPool";

// Under ["subscription"], so the audit spine's subscription invalidation refreshes it too.
export const premiumPoolQuery = queryOptions({
    queryKey: ["subscription", "premium-pool"],
    queryFn: () => getPremiumPool(),
    staleTime: 60_000,
    retry: false,
});

export default function usePremiumPool(enabled = true) {
    return useQuery({ ...premiumPoolQuery, enabled });
}

export function usePremiumPoolPreview(size: number | null) {
    return useQuery({
        queryKey: ["subscription", "premium-pool", "preview", size],
        queryFn: () => previewPremiumPool(size as number),
        enabled: size !== null,
        staleTime: 0,
        retry: false,
    });
}

// The server decides the charge, so the new size shows only once it answers.
export function useSetPremiumPoolSize() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: setPremiumPoolSize,
        onError: () => void queryClient.invalidateQueries({ queryKey: premiumPoolQuery.queryKey }),
        onSuccess: (data) => {
            queryClient.setQueryData(premiumPoolQuery.queryKey, data);
            void queryClient.invalidateQueries({ queryKey: ["subscription"] });
        },
    });
}
