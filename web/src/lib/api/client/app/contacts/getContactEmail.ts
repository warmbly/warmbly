import type { UniboxEmailDetail } from "@/lib/api/models/app/unibox/UniboxEmail";
import Request from "../../Request";

export type SentCopy = Pick<UniboxEmailDetail, "id" | "from" | "to" | "cc" | "bcc" | "subject" | "body_html" | "body_plain" | "body_truncated">;

export default function getContactEmail(contactId: string, taskId: string, signal: AbortSignal) {
    return Request<SentCopy>({
        method: "GET",
        url: `/contacts/${contactId}/emails/${taskId}`,
        authorization: true,
        preserveJson: true,
        signal,
    });
}
