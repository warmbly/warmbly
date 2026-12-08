import { useMutation, useQueryClient } from "@tanstack/react-query";
import setPremiumPoolPreference from "@/lib/api/client/app/emails/premiumPoolPreference";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import type { PremiumPoolPreference } from "@/lib/api/models/app/subscription/PremiumPool";
import { patchQueries, restoreQueries, settle, updateEntity } from "@/lib/api/hooks/optimistic";
import { mailboxMutationKey } from "./useUpdateEmail";

// Optimistic: the choice shows on the click and is undone if the server refuses it.
export default function usePremiumPoolPreference(id: string) {
    const queryClient = useQueryClient();
    const keys = [["emails", "list"], ["emails", id]];
    return useMutation({
        mutationKey: [...mailboxMutationKey(id), "premium-pool"],
        mutationFn: (preference: PremiumPoolPreference) => setPremiumPoolPreference(id, preference),
        onMutate: async (preference) => ({
            snapshot: await patchQueries(
                queryClient,
                keys,
                updateEntity<Inbox>(id, (row) => ({ ...row, premium_pool_preference: preference })),
            ),
        }),
        onError: (_err, _preference, context) => restoreQueries(queryClient, context?.snapshot),
        onSettled: () => settle(queryClient, mailboxMutationKey(id), [["emails", "list"]]),
    });
}
