import Foundation

/// Campaign access; restricted members reach only `scopeAwareRoutes`/`scopeActionRoutes` (resource_scope.go), so other surfaces hide despite role permissions.
@MainActor
struct CampaignAccess {
    let session: SessionStore

    var restricted: Bool { session.restricted }
    private var full: Bool { !session.restricted }

    // MARK: Reads

    var view: Bool { session.can(.viewCampaigns) }
    /// GET /campaigns/:id/steps, /logs, /ab-variants and the campaign analytics.
    var readSteps: Bool { view }
    var readLogs: Bool { view }
    var readAnalytics: Bool { session.can(.viewAnalytics) }
    /// Senders, segments, attachments, advanced, send plan, review, forms, placement and previews are outside the restricted allowlist.
    var readExtras: Bool { full && view }
    /// The leads browser searches contacts, which needs view_contacts and is never scope-aware.
    var readLeads: Bool { full && session.can(.viewContacts) }
    var readForms: Bool { readExtras }
    var openForm: Bool { full && session.can(.viewContacts) }
    var readPlacement: Bool { readExtras }

    // MARK: Writes a restricted member may make in scope

    /// PATCH /campaigns/:id, without senders, folders, tracking domain, CC or BCC when restricted.
    var editCampaign: Bool { session.canAct(.manageCampaigns) }
    var editSchedule: Bool { editCampaign }
    /// Steps: email, wait and end only when restricted.
    var editSteps: Bool { session.canAct(.manageCampaigns) }
    /// POST /campaigns/:id/start, which also resumes.
    var start: Bool { session.canAct(.sendCampaigns) }
    /// POST /campaigns/:id/stop takes either permission, so whoever runs a campaign can always halt it.
    var pause: Bool { session.canAct(.sendCampaigns) || session.canAct(.manageCampaigns) }
    /// Mark a lead as replied by hand, and undo it.
    var markReplied: Bool { session.canAct(.manageCampaigns) }

    /// Step action types a restricted member may set; everything else touches data outside the campaign.
    nonisolated static let scopedStepActions: Set<String> = ["wait", "end"]

    /// Whether the one status change a campaign offers now is this member's to make.
    func allows(_ action: CampaignToggleAction) -> Bool { action.isStart ? start : pause }

    func stepActionAllowed(_ type: String) -> Bool {
        full || Self.scopedStepActions.contains(type)
    }

    // MARK: Writes only an unrestricted member may make

    var create: Bool { full && session.canAct(.manageCampaigns) }
    var delete: Bool { full && session.canAct(.manageCampaigns) }
    var duplicate: Bool { create }
    var editSenders: Bool { full && session.canAct(.manageCampaigns) }
    var editAudience: Bool { full && session.canAct(.manageCampaigns) }
    var editPreferences: Bool { full && session.canAct(.manageCampaigns) }
    var editAdvanced: Bool { full && session.canAct(.manageSettings) }
    var bulkStart: Bool { full && start }
    var bulkPause: Bool { full && pause }
    var bulkDelete: Bool { delete }
    var holdLeads: Bool { full && session.canAct(.manageCampaigns) }
    var editLeadCopies: Bool { holdLeads && session.can(.viewContacts) }
    var testSend: Bool { full && session.canAct(.sendCampaigns) }
    var preflight: Bool { testSend }
    var editPlacementMonitor: Bool { full && session.canAct(.sendCampaigns) }
    var preview: Bool { readExtras }
    var estimate: Bool { readExtras }
    var useAI: Bool { full && session.canAct(.manageCampaigns) && session.can(.useAI) }
    /// The shared image library lists and uploads through /email-images, outside the restricted allowlist.
    var imageLibrary: Bool { full && session.canAct(.manageCampaigns) }
    /// Contact custom fields come from /contacts/custom-fields.
    var customFields: Bool { full && session.can(.viewContacts) }

    // MARK: Pickers and links into other areas

    /// GET /segments, the list a linked segment is chosen from, needs view_contacts.
    var pickSegments: Bool { editAudience && session.can(.viewContacts) }
    /// GET /social/accounts names the accounts and needs manage_emails.
    var readSocialAccounts: Bool { full && session.can(.manageEmails) }
    var pickSocial: Bool { editAudience && readSocialAccounts }
    /// GET /campaigns/:id/ab-analysis is outside the restricted allowlist and needs view_analytics.
    var readABAnalysis: Bool { readExtras && session.can(.viewAnalytics) }
    /// A mailbox's own screen lives under Mailboxes, which needs manage_emails across the workspace.
    var openMailbox: Bool { full && session.can(.manageEmails) }
}
