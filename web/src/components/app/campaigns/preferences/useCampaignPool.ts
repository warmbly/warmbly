import React from "react";
import useEmails from "@/lib/api/hooks/app/emails/useEmails";

/** The active mailboxes a campaign sends from (ResolveCampaignSenderPool): picked and tagged ones, else every mailbox unless it picks by hand. */
export default function useCampaignPool(emailTags: string[] | undefined, explicitAccounts: string[], strategy: string | undefined) {
    const { emails, isLoading, isSuccess, hasNextPage } = useEmails({ query: "", tag: "" });
    const pool = React.useMemo(() => {
        const explicit = new Set(explicitAccounts);
        const tags = new Set(emailTags);
        const picked = explicit.size || tags.size
            ? emails.filter((e) => explicit.has(e.id) || (e.tags ?? []).some((t) => tags.has(t)))
            : strategy === "explicit" ? [] : emails;
        return picked.filter((e) => e.status === "active");
    }, [emails, emailTags, explicitAccounts, strategy]);
    return { pool, emails, isLoading, complete: isSuccess && !hasNextPage };
}
