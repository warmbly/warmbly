import { useMutation, useQueryClient } from "@tanstack/react-query";
import moveFolder, { type FilableFolder } from "@/lib/api/client/app/unibox/moveFolder";
import { removeThreadsFromLists } from "./listCache";

interface MoveFolderInput {
    /** Explicit message ids, for a caller that has the thread loaded. */
    ids?: string[];
    folder: FilableFolder;
    /**
     * Conversations to file. Their rows leave the open list at once, and the
     * server files every message in each, which a list row could not name.
     */
    threadIds?: string[];
    /** Runs once the rows have gone and before anything is sent. */
    before?: () => Promise<void>;
}

export default function useMoveFolder() {
    const queryClient = useQueryClient();

    return useMutation({
        mutationFn: async ({ ids, folder, threadIds, before }: MoveFolderInput) => {
            await before?.();
            await moveFolder({ ids, threadIds, folder });
        },
        // The rows go now; the refetch below confirms it.
        onMutate: async ({ threadIds, folder }) => {
            if (!threadIds?.length) return;
            return { filing: await removeThreadsFromLists(queryClient, threadIds, folder) };
        },
        onSuccess: (_data, _input, context) => context?.filing.settle(),
        onError: (_err, _input, context) => context?.filing.abort(),
        // A move changes which scopes the thread belongs to and every folder's
        // counts, so the whole unibox tree is re-read rather than patched. On
        // error that same re-read is what puts the row back.
        onSettled: () => {
            queryClient.invalidateQueries({ queryKey: ["unibox"] });
        },
    });
}
