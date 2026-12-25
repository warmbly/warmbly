import type UniboxThread from "@/lib/api/models/app/unibox/UniboxThread";
import Request from "../../Request";

export default async function getThread(
    threadId: string,
    opts: { emailId?: string; limit?: number; cursor?: string; signal?: AbortSignal } = {},
): Promise<UniboxThread> {
    const params = new URLSearchParams();
    params.append("thread_id", threadId);
    if (opts.emailId) params.append("email_id", opts.emailId);
    if (opts.limit) params.append("limit", String(opts.limit));
    if (opts.cursor) params.append("cursor", opts.cursor);

    return await Request<UniboxThread>({
        method: "GET",
        url: `/unibox/thread?${params.toString()}`,
        authorization: true,
        signal: opts.signal,
    })
}
