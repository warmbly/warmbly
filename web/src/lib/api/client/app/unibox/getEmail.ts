import type { UniboxEmailDetail, UniboxReplyHistory } from "@/lib/api/models/app/unibox/UniboxEmail";
import Request from "../../Request";

export default async function getEmail(id: string, signal?: AbortSignal): Promise<UniboxEmailDetail> {
    return await Request<UniboxEmailDetail>({
        method: "GET",
        url: `/unibox/${id}`,
        // The reader orders read and unread writes through PATCH /unibox/seen.
        params: { mark_seen: false },
        authorization: true,
        signal,
    })
}

export function getReplyHistory(id: string, signal?: AbortSignal) {
    return Request<UniboxReplyHistory>({
        method: "GET",
        url: `/unibox/${id}/reply-history`,
        authorization: true,
        signal,
    })
}
