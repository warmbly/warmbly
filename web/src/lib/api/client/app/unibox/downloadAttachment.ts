import type { ReceivedAttachment } from "../../../models/app/unibox/UniboxEmail";
import Request from "../../Request";

/** Saves one file of a message. The route needs the bearer token, so a plain link cannot fetch it. */
export default async function downloadAttachment(emailId: string, file: ReceivedAttachment): Promise<void> {
    const blob = await Request<Blob>({
        method: "GET",
        url: `/unibox/${emailId}/attachments/${file.id}`,
        authorization: true,
        responseType: "blob",
    });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = file.filename || "attachment";
    a.click();
    URL.revokeObjectURL(url);
}
