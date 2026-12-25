import Request from "../../Request";

// AIThreadDraft mirrors the backend models.AIThreadDraft: a suggested reply the
// inbox agent drafted for an inbound human reply. An automatic reply has a short cancellation window.
export interface AIThreadDraft {
    id: string
    organization_id: string
    email_account_id: string
    owner_user_id: string
    thread_id: string
    source_message_id?: string | null
    contact_id?: string | null
    campaign_id?: string | null
    to_addr: string
    subject: string
    in_reply_to: string
    body: string
    intent_class: string
    automatic_reply?: "interested" | "details" | "meeting"
    confidence: number
    model: string
    status: "pending" | "approved" | "discarded"
    // attachment_ids are the files an approval sends; servers before #1400 omit it.
    attachment_ids?: string[]
    // attachments describes attachment_ids for review; filled by GET /unibox/agent-drafts.
    attachments?: AgentDraftAttachment[]
    created_at: Date
    updated_at: Date
}

// AgentDraftAttachment is a file uploaded with POST /unibox/attachments.
export interface AgentDraftAttachment {
    id: string
    filename: string
    size: number
    mime_type: string
}

// Fetch the open thread directly, even when the workspace has more than 100 pending drafts.
export async function listAgentDrafts(threadId: string, signal?: AbortSignal): Promise<{ data: AIThreadDraft[] }> {
    return await Request<{ data: AIThreadDraft[] }>({
        method: "GET",
        url: `/unibox/agent-drafts?thread_id=${encodeURIComponent(threadId)}`,
        authorization: true,
        signal,
    })
}

// approveAgentDraft sends the draft (optionally with an edited body) through the
// normal reply path and marks it approved.
export async function approveAgentDraft(id: string, body?: string): Promise<{ task_id: string }> {
    return await Request<{ task_id: string }>({
        method: "POST",
        url: `/unibox/agent-drafts/${id}/approve`,
        data: body != null ? { body } : {},
        authorization: true,
    })
}

// discardAgentDraft dismisses a pending draft without sending.
export async function discardAgentDraft(id: string): Promise<{ status: string }> {
    return await Request<{ status: string }>({
        method: "POST",
        url: `/unibox/agent-drafts/${id}/discard`,
        authorization: true,
    })
}
