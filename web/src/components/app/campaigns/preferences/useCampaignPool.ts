import React from "react";
import useEmails from "@/lib/api/hooks/app/emails/useEmails";

/** The active mailboxes a campaign sends from (ResolveCampaignSenderPool): picked and tagged ones, else every mailbox unless it picks by hand. */
export default function useCampaignPool(emailTags: string[] | undefined, explicitAccounts: string[], strategy: string | undefined) {
    const { emails, isPending, isSuccess, hasNextPage, isIncomplete, isLoadingError, fetchNextPage, refetch } = useEmails({ query: "", tag: "" });
    const pool = React.useMemo(() => {
        const explicit = new Set(explicitAccounts);
        const tags = new Set(emailTags);
        const picked = explicit.size || tags.size
            ? emails.filter((e) => explicit.has(e.id) || (e.tags ?? []).some((t) => tags.has(t)))
            : strategy === "explicit" ? [] : emails;
        return picked.filter((e) => e.status === "active");
    }, [emails, emailTags, explicitAccounts, strategy]);
    // A failed page, the first included, leaves the pool short until it is asked for again.
    const retry = isIncomplete || isLoadingError ? () => void (isLoadingError ? refetch() : fetchNextPage()) : undefined;
    // Pages are still missing; a failed refresh of a whole list is not that.
    const loading = isPending || hasNextPage;
    return { pool, emails, loading, complete: isSuccess && !hasNextPage, retry };
}
