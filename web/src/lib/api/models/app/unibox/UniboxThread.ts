// GET /unibox/thread returns previews. GET /unibox/:id supplies the body.

export interface UniboxThreadMessage {
    id: string
    email_id: string
    thread_id: string
    from_addr: string[]
    to_addr: string[]
    cc?: string[]
    reply_to?: string[]
    subject: string
    snippet: string
    internal_date: Date
    seen: boolean
    ai_draft_skip_reason?: string
    /** The workspace mailbox that sent the email this one replies to, when another mailbox holds it. */
    answers_mailbox_id?: string
    sent_copy?: boolean
    message_id?: string
    reply_parent_id?: string
    exclude_from_reply?: boolean
}

export default interface UniboxThread {
    data: UniboxThreadMessage[]
    pagination: {
        has_more: boolean
        next_cursor: string | null
    }
}
