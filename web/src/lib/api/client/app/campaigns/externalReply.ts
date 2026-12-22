import type { ExternalReply } from "@/lib/api/models/app/contacts/Contact";
import Request from "../../Request";

export function markExternalReply(campaignId: string, ids: string[], input: Pick<ExternalReply, "source" | "stop_scope" | "note">) {
    const bulk = ids.length > 1;
    return Request<{ changed: number }>({
        method: "POST",
        url: `/campaigns/${campaignId}/leads/${bulk ? "bulk" : ids[0]}/external-reply`,
        data: bulk ? { ...input, contact_ids: ids } : input,
        authorization: true,
    });
}

export function undoExternalReply(campaignId: string, contactId: string, replyId: string) {
    return Request<{ changed: number }>({
        method: "DELETE",
        url: `/campaigns/${campaignId}/leads/${contactId}/external-reply/${replyId}`,
        authorization: true,
    });
}
