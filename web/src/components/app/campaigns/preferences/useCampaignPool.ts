import React from "react";
import useEmails from "@/lib/api/hooks/app/emails/useEmails";

/** The active mailboxes a campaign sends from: explicit senders and tagged ones, else every mailbox. */
export default function useCampaignPool(emailTags: string[] | undefined, explicitAccounts: string[]) {
    const { emails, isLoading, isSuccess, hasNextPage } = useEmails({ query: "", tag: "" });
    const pool = React.useMemo(() => {
        const explicit = new Set(explicitAccounts);
        const tags = new Set(emailTags);
        const picked = explicit.size || tags.size
            ? emails.filter((e) => explicit.has(e.id) || (e.tags ?? []).some((t) => tags.has(t)))
            : emails;
        return picked.filter((e) => e.status === "active");
    }, [emails, emailTags, explicitAccounts]);
    return { pool, emails, isLoading, complete: isSuccess && !hasNextPage };
}
