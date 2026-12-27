export interface AutomaticReplies {
    interested?: string
    details?: string
    meeting?: string
    booking_url?: string
    other_conversations?: boolean
    pipeline_id?: string
    stage_id?: string
}

export default interface Organization {
    id: string
    name: string
    category?: "standard" | "test"
    avatar?: string
    // Public URL of the workspace avatar, null/undefined when none is set.
    avatar_url?: string | null
    plan?: string
    // Built-in role id or a custom role's name.
    role: string
    // Caller's effective permission bitmask in this org (custom-role aware).
    permissions?: number
    // "restricted" reaches only the campaigns and mailboxes granted to the caller.
    access_scope?: "workspace" | "restricted"
    // What a restricted caller may act with inside their grants (roles that act in scope); 0 is read-only.
    scope_actions?: number
    created_at: Date
    // Org-wide team presence privacy (admin-controlled). When false, the
    // realtime service stops broadcasting that signal to teammates.
    presence_show_online?: boolean
    presence_show_activity?: boolean
    // AI voice profile (manage_settings). Grounds every AI writing surface.
    product_description?: string
    icp_notes?: string
    voice_profile?: string
    ai_language?: string
    // Inbox agent opt-in (manage_settings, paid). When on, an inbound human
    // reply gets an AI-drafted suggested reply awaiting review in the unibox.
    inbox_agent_enabled?: boolean
    inbox_agent_all_replies?: boolean
    inbox_reply_rules?: AutomaticReplies
    // Workspace-shared assistant history (manage_settings). When on, every
    // member with the Use AI permission sees and can continue every
    // assistant conversation in the workspace.
    assistant_shared_history?: boolean
    // Workspace timezone (manage_settings), an IANA name or "" when not set.
    // New campaigns start their schedule in it; a mailbox with no timezone of
    // its own keeps its warmup hours and working hours in it.
    timezone?: string
    // The agency this workspace is a client of, when it is one; its owner can always leave.
    agency?: { id: string; name: string; can_leave?: boolean }
    // The reseller that manages and bills this workspace, when one does (GET /organization/current only).
    partner?: PartnerManaged
}

export interface PartnerManaged {
    // Shown as "Billed through <display_name>".
    display_name: string
    // suspended and cancelled leave the workspace read-only with sending and warmup paused.
    state: "active" | "suspended" | "cancelled"
    suspended_reason?: "billing" | "admin" | "reseller"
    deletes_at?: string
}
