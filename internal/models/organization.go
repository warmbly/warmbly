package models

import (
	"time"

	"github.com/google/uuid"
)

type OrganizationCategory string

const (
	OrganizationCategoryStandard OrganizationCategory = "standard"
	OrganizationCategoryTest     OrganizationCategory = "test"
)

// Organization represents a multi-user organization/workspace
type Organization struct {
	Category    OrganizationCategory `json:"category"`
	ID          uuid.UUID            `json:"id"`
	Name        string               `json:"name"`
	Slug        *string              `json:"slug,omitempty"`
	AvatarURL   *string              `json:"avatar_url,omitempty"`
	OwnerUserID uuid.UUID            `json:"owner_user_id"`
	CreatedAt   time.Time            `json:"created_at"`
	UpdatedAt   time.Time            `json:"updated_at"`

	// Soft-delete window. When DeletionScheduledFor is non-nil the
	// organization is "pending deletion" and will be hard-deleted at
	// that timestamp unless cancelled.
	DeletionScheduledAt  *time.Time `json:"deletion_scheduled_at,omitempty"`
	DeletionScheduledFor *time.Time `json:"deletion_scheduled_for,omitempty"`

	// Team presence privacy (org-wide, admin-controlled). When
	// PresenceShowOnline is false the realtime service tracks no member, so
	// nobody can see who is online. When PresenceShowActivity is false, online
	// is still shown but the viewing/editing detail is stripped. The realtime
	// service reads both on channel join.
	PresenceShowOnline   bool `json:"presence_show_online"`
	PresenceShowActivity bool `json:"presence_show_activity"`

	// AI voice profile: org grounding folded into every AI writing surface via
	// generation.BuildVoiceRules. All optional; empty falls back to the built-in
	// humanizer rules. Gated behind manage_settings.
	ProductDescription string `json:"product_description"`
	ICPNotes           string `json:"icp_notes"`
	VoiceProfile       string `json:"voice_profile"`
	AILanguage         string `json:"ai_language"`

	// Drafting and automatic replies are separate workspace opt-ins.
	InboxAgentEnabled      bool            `json:"inbox_agent_enabled"`
	InboxAgentAllReplies   bool            `json:"inbox_agent_all_replies"`
	InboxReplyRules        InboxReplyRules `json:"inbox_reply_rules"`
	InboxReplyAuthorizedBy *uuid.UUID      `json:"-"`

	// AssistantSharedHistory makes assistant conversations workspace-shared:
	// every member with the use-AI permission sees and can continue every
	// conversation instead of only their own. Off by default (private
	// history); admin-controlled (manage_settings).
	AssistantSharedHistory bool `json:"assistant_shared_history"`

	// Timezone is the workspace's IANA zone: the default a new campaign's
	// schedule is created in, and the clock a mailbox with no timezone of its
	// own keeps its warmup hours and working hours in. Empty means not set.
	Timezone string `json:"timezone"`

	// Joined data
	Owner *User `json:"owner,omitempty"`
}

// IsPendingDeletion reports whether the organization is currently
// scheduled for a delayed hard delete.
func (o *Organization) IsPendingDeletion() bool {
	return o.DeletionScheduledFor != nil
}

// OrganizationMember represents a user's membership in an organization
type OrganizationMember struct {
	ID             uuid.UUID `json:"id"`
	OrganizationID uuid.UUID `json:"organization_id"`
	UserID         uuid.UUID `json:"user_id"`
	Role           string    `json:"role"`
	// RoleID is the member's primary role (first assigned), kept for legacy
	// single-role consumers. Roles is the full assigned set; Permissions is
	// the effective OR snapshot across all of them.
	RoleID      *uuid.UUID             `json:"role_id,omitempty"`
	Roles       []MemberRole           `json:"roles,omitempty"`
	Permissions OrganizationPermission `json:"permissions"`
	InvitedBy   *uuid.UUID             `json:"invited_by,omitempty"`
	InvitedAt   time.Time              `json:"invited_at"`
	AcceptedAt  *time.Time             `json:"accepted_at,omitempty"`
	// AccessScope is which resources the role applies to; Access is filled where the grants are listed.
	AccessScope AccessScope   `json:"access_scope"`
	Access      *MemberAccess `json:"access,omitempty"`
	// ScopeActions are the permissions a restricted member may act with inside their grants, where listed.
	ScopeActions OrganizationPermission `json:"scope_actions,omitempty"`

	// Joined data
	User         *User         `json:"user,omitempty"`
	Organization *Organization `json:"organization,omitempty"`
	// Agency is the agency the workspace is a client of, filled on the caller's own membership list.
	Agency *AgencyRef `json:"agency,omitempty"`

	// Flattened convenience fields populated from the joined user, so clients
	// can read member.email / member.name directly (the member list UIs,
	// assignee pickers, and team pickers all rely on these).
	Email string `json:"email"`
	Name  string `json:"name"`
}

// HasPermission checks if the member has a specific permission. The owner always
// has every permission by definition (RolePermissions[RoleOwner] == AllPermissions),
// so it is granted regardless of the stored mask — this matches the web client,
// which short-circuits owners, and keeps an owner from ever being locked out of
// their own org by a bad/empty stored permissions value.
func (m *OrganizationMember) HasPermission(perm OrganizationPermission) bool {
	if m.IsOwner() {
		return true
	}
	return m.Permissions.HasPermission(perm)
}

// IsOwner returns true if the member is the organization owner
func (m *OrganizationMember) IsOwner() bool {
	return m.Role == string(RoleOwner)
}

// IsRestricted reports whether the member reaches only the resources granted to them.
func (m *OrganizationMember) IsRestricted() bool {
	return m != nil && !m.IsOwner() && m.AccessScope == AccessScopeRestricted
}

// OrganizationInvitation represents a pending invitation to join an organization
type OrganizationInvitation struct {
	ID             uuid.UUID              `json:"id"`
	OrganizationID uuid.UUID              `json:"organization_id"`
	Email          string                 `json:"email"`
	Role           string                 `json:"role"`
	RoleID         *uuid.UUID             `json:"role_id,omitempty"`
	Roles          []MemberRole           `json:"roles,omitempty"`
	Permissions    OrganizationPermission `json:"permissions"`
	InvitedBy      uuid.UUID              `json:"invited_by"`
	Token          string                 `json:"-"` // Never expose token in JSON
	ExpiresAt      time.Time              `json:"expires_at"`
	CreatedAt      time.Time              `json:"created_at"`
	Access         *MemberAccess          `json:"access,omitempty"`
	// Expired is set on rows listed for sending again; such an invitation grants nothing.
	Expired bool `json:"expired,omitempty"`

	// Joined data
	Organization  *Organization `json:"organization,omitempty"`
	InvitedByUser *User         `json:"invited_by_user,omitempty"`
}

// IsExpired returns true if the invitation has expired
func (i *OrganizationInvitation) IsExpired() bool {
	return time.Now().After(i.ExpiresAt)
}

// EnterpriseInquiry represents a contact request for enterprise pricing
type EnterpriseInquiry struct {
	ID              uuid.UUID  `json:"id"`
	CompanyName     string     `json:"company_name"`
	ContactName     string     `json:"contact_name"`
	ContactEmail    string     `json:"contact_email"`
	EstimatedVolume *int       `json:"estimated_volume,omitempty"`
	TeamSize        *int       `json:"team_size,omitempty"`
	Notes           string     `json:"notes,omitempty"`
	Status          string     `json:"status"`
	CreatedAt       time.Time  `json:"created_at"`
	ProcessedAt     *time.Time `json:"processed_at,omitempty"`
	ProcessedBy     *uuid.UUID `json:"processed_by,omitempty"`
}

// EnterpriseInquiryStatus represents the status of an enterprise inquiry
type EnterpriseInquiryStatus string

const (
	EnterpriseInquiryStatusPending   EnterpriseInquiryStatus = "pending"
	EnterpriseInquiryStatusContacted EnterpriseInquiryStatus = "contacted"
	EnterpriseInquiryStatusConverted EnterpriseInquiryStatus = "converted"
	EnterpriseInquiryStatusDeclined  EnterpriseInquiryStatus = "declined"
)

// CreateOrganizationRequest represents the request to create a new organization
type CreateOrganizationRequest struct {
	Name string `json:"name" binding:"required"`
	// Timezone is the workspace timezone, an IANA name. Optional.
	Timezone string `json:"timezone,omitempty"`
}

// UpdateOrganizationRequest represents the request to update an organization
type UpdateOrganizationRequest struct {
	Name *string `json:"name,omitempty"`
	Slug *string `json:"slug,omitempty"`
	// Org-wide team presence privacy toggles (admin-controlled).
	PresenceShowOnline   *bool `json:"presence_show_online,omitempty"`
	PresenceShowActivity *bool `json:"presence_show_activity,omitempty"`
	// AI voice profile (manage_settings). Pointers so an unset field is left
	// unchanged; empty string clears it.
	ProductDescription *string `json:"product_description,omitempty"`
	ICPNotes           *string `json:"icp_notes,omitempty"`
	VoiceProfile       *string `json:"voice_profile,omitempty"`
	AILanguage         *string `json:"ai_language,omitempty"`
	// InboxAgentEnabled opts the org in/out of the inbox agent (manage_settings).
	InboxAgentEnabled      *bool            `json:"inbox_agent_enabled,omitempty"`
	InboxAgentAllReplies   *bool            `json:"inbox_agent_all_replies,omitempty"`
	InboxReplyRules        *InboxReplyRules `json:"inbox_reply_rules,omitempty"`
	InboxReplyAuthorizedBy *uuid.UUID       `json:"-"`
	// AssistantSharedHistory toggles workspace-shared assistant conversations
	// (manage_settings).
	AssistantSharedHistory *bool `json:"assistant_shared_history,omitempty"`
	// Timezone is the workspace timezone (manage_settings). An IANA name;
	// empty string clears it.
	Timezone *string `json:"timezone,omitempty"`
}

// InviteMemberRequest represents the request to invite a new member
type InviteMemberRequest struct {
	Email string `json:"email" binding:"required,email"`
	// RoleIDs are the workspace roles the invitee lands in (at least one).
	// RoleID stays accepted as a single-role shorthand.
	RoleIDs []uuid.UUID `json:"role_ids,omitempty"`
	RoleID  *uuid.UUID  `json:"role_id,omitempty"`
	// Access restricts the invitee from the moment they join; absent is the entire workspace.
	Access *MemberAccess `json:"access,omitempty"`
}

// Resolved returns the requested role ids, merging the single-role shorthand.
func (r *InviteMemberRequest) Resolved() []uuid.UUID {
	ids := append([]uuid.UUID(nil), r.RoleIDs...)
	if r.RoleID != nil {
		ids = append(ids, *r.RoleID)
	}
	return dedupeUUIDs(ids)
}

// UpdateMemberRequest represents the request to update a member's role/permissions
type UpdateMemberRequest struct {
	// RoleIDs replaces the member's assigned role set (at least one). RoleID
	// stays accepted as a single-role shorthand.
	RoleIDs []uuid.UUID `json:"role_ids,omitempty"`
	RoleID  *uuid.UUID  `json:"role_id,omitempty"`
}

// Resolved returns the requested role ids, merging the single-role shorthand.
func (r *UpdateMemberRequest) Resolved() []uuid.UUID {
	ids := append([]uuid.UUID(nil), r.RoleIDs...)
	if r.RoleID != nil {
		ids = append(ids, *r.RoleID)
	}
	return dedupeUUIDs(ids)
}

func dedupeUUIDs(ids []uuid.UUID) []uuid.UUID {
	seen := make(map[uuid.UUID]struct{}, len(ids))
	out := make([]uuid.UUID, 0, len(ids))
	for _, id := range ids {
		if id == uuid.Nil {
			continue
		}
		if _, ok := seen[id]; ok {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out
}

// MemberRole is a lightweight role reference for rendering a member's
// assigned roles (chips) without the full permission payload.
type MemberRole struct {
	ID    uuid.UUID `json:"id"`
	Name  string    `json:"name"`
	Color string    `json:"color"`
}

// OrganizationRole is an org-scoped custom role: a named permission set
// members can be assigned to. Editing a role writes through to every
// assigned member's permissions snapshot, so all permission readers stay
// JOIN-free.
type OrganizationRole struct {
	ID             uuid.UUID              `json:"id"`
	OrganizationID uuid.UUID              `json:"organization_id"`
	Name           string                 `json:"name"`
	Description    string                 `json:"description"`
	Color          string                 `json:"color"`
	Permissions    OrganizationPermission `json:"permissions"`
	// ActsInScope lets a restricted member holding the role act with its scope action permissions, not only read.
	ActsInScope bool      `json:"acts_in_scope"`
	MemberCount int       `json:"member_count"`
	CreatedAt   time.Time `json:"created_at"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// CreateOrganizationRoleRequest creates a custom role.
type CreateOrganizationRoleRequest struct {
	Name        string `json:"name" binding:"required"`
	Description string `json:"description,omitempty"`
	Color       string `json:"color,omitempty"`
	Permissions uint16 `json:"permissions"`
	ActsInScope bool   `json:"acts_in_scope,omitempty"`
}

// UpdateOrganizationRoleRequest edits a custom role (edits propagate to
// every member assigned to it).
type UpdateOrganizationRoleRequest struct {
	Name        *string `json:"name,omitempty"`
	Description *string `json:"description,omitempty"`
	Color       *string `json:"color,omitempty"`
	Permissions *uint16 `json:"permissions,omitempty"`
	ActsInScope *bool   `json:"acts_in_scope,omitempty"`
}

// TransferOwnershipRequest represents the request to transfer organization ownership
type TransferOwnershipRequest struct {
	NewOwnerUserID uuid.UUID `json:"new_owner_user_id" binding:"required"`
}

// AcceptInvitationRequest represents the request to accept an invitation
type AcceptInvitationRequest struct {
	// Either a secure token (public /invite link) or the invitation id (the
	// logged-in user accepting from their own pending list).
	Token        string     `json:"token,omitempty"`
	InvitationID *uuid.UUID `json:"invitation_id,omitempty"`
}

// InvitationPreview is the safe, public view of an invitation rendered on the
// /invite landing page. It deliberately omits the token, permissions bitmask,
// and ids — only what a human needs to decide to accept.
type InvitationPreview struct {
	OrganizationName   string       `json:"organization_name"`
	OrganizationAvatar string       `json:"organization_avatar,omitempty"`
	InviterName        string       `json:"inviter_name,omitempty"`
	Email              string       `json:"email"`
	Roles              []MemberRole `json:"roles"`
	Expired            bool         `json:"expired"`
}

// OrganizationCounts represents resource counts for an organization
type OrganizationCounts struct {
	TotalCampaigns  int `json:"total_campaigns"`
	ActiveCampaigns int `json:"active_campaigns"`
	TotalContacts   int `json:"total_contacts"`
	TotalMembers    int `json:"total_members"`
	EmailAccounts   int `json:"email_accounts"`
	EmailsSentToday int `json:"emails_sent_today"`
}

// OrganizationLimits represents the limits for an organization based on their plan
type OrganizationLimits struct {
	MaxCampaigns       *int `json:"max_campaigns,omitempty"`
	MaxActiveCampaigns *int `json:"max_active_campaigns,omitempty"`
	MaxTeamMembers     *int `json:"max_team_members,omitempty"`
	MaxEmailAccounts   *int `json:"max_email_accounts,omitempty"`
	MaxContacts        *int `json:"max_contacts,omitempty"`
	DailyCampaignLimit *int `json:"daily_campaign_limit,omitempty"`
}

// OrganizationWithLimits combines organization with its limits and counts
type OrganizationWithLimits struct {
	Organization
	Limits *OrganizationLimits `json:"limits,omitempty"`
	Counts *OrganizationCounts `json:"counts,omitempty"`
	// Agency is the agency this workspace is a client of, when it is one.
	Agency *AgencyRef `json:"agency,omitempty"`
	// Partner is the reseller that bills this workspace, when one does.
	Partner *PartnerManagedRef `json:"partner,omitempty"`
}

// OrganizationLimitOverrides is the per-org override row. Each numeric
// field uses 0 as the "no override, inherit from plan" sentinel —
// resolution happens in GetEffectiveLimits, not here. The row is upsert-
// only; reverting an override is a write of 0 so the granted_by audit
// trail survives across revisions.
type OrganizationLimitOverrides struct {
	OrganizationID     uuid.UUID  `json:"organization_id"`
	MaxCampaigns       int        `json:"max_campaigns"`
	MaxActiveCampaigns int        `json:"max_active_campaigns"`
	MaxTeamMembers     int        `json:"max_team_members"`
	MaxEmailAccounts   int        `json:"max_email_accounts"`
	MaxContacts        int        `json:"max_contacts"`
	DailyCampaignLimit int        `json:"daily_campaign_limit"`
	GrantedBy          *uuid.UUID `json:"granted_by,omitempty"`
	GrantedAt          time.Time  `json:"granted_at"`
	UpdatedAt          time.Time  `json:"updated_at"`
	Notes              string     `json:"notes"`
}

// UpdateOrgOverridesRequest is the payload for PUT /admin/organizations/:id/overrides.
// Pointer fields so the caller can leave any column untouched; setting
// a value to 0 explicitly removes that column's override.
type UpdateOrgOverridesRequest struct {
	MaxCampaigns       *int    `json:"max_campaigns,omitempty"`
	MaxActiveCampaigns *int    `json:"max_active_campaigns,omitempty"`
	MaxTeamMembers     *int    `json:"max_team_members,omitempty"`
	MaxEmailAccounts   *int    `json:"max_email_accounts,omitempty"`
	MaxContacts        *int    `json:"max_contacts,omitempty"`
	DailyCampaignLimit *int    `json:"daily_campaign_limit,omitempty"`
	Notes              *string `json:"notes,omitempty"`
}

// MailboxAllowanceBasis says where a workspace's mailbox allowance comes from,
// so the dashboard can explain the number rather than only state it.
type MailboxAllowanceBasis string

const (
	// MailboxAllowanceUnlimited: no billing provider, or a plan with no daily
	// send cap. Allowance is nil.
	MailboxAllowanceUnlimited MailboxAllowanceBasis = "unlimited"
	// MailboxAllowanceFree: an unsubscribed workspace, FreeWorkspaceMailboxLimit.
	MailboxAllowanceFree MailboxAllowanceBasis = "free"
	// MailboxAllowanceOverride: an operator-approved limit-increase request.
	MailboxAllowanceOverride MailboxAllowanceBasis = "override"
	// MailboxAllowancePlan: the plan carries an explicit mailbox column.
	MailboxAllowancePlan MailboxAllowanceBasis = "plan"
	// MailboxAllowanceFairUse: the plan's daily sends divided by
	// config.FairUseSendsPerMailbox.
	MailboxAllowanceFairUse MailboxAllowanceBasis = "fair_use"
)

// MailboxAllowance is how many mailboxes a workspace may hold and why. It is
// what every connect path checks and what GET /emails/allowance returns.
type MailboxAllowance struct {
	// Used is the number of mailboxes connected right now.
	Used int `json:"used"`
	// Allowance is the cap; nil means unlimited.
	Allowance *int `json:"allowance"`
	// Remaining is Allowance minus Used, never negative; nil when unlimited.
	Remaining *int                  `json:"remaining"`
	Basis     MailboxAllowanceBasis `json:"basis"`
	// SendsPerMailbox is the fair-use divisor, so the dashboard can say
	// "one mailbox per daily send" with the real number.
	SendsPerMailbox int `json:"sends_per_mailbox"`
	// PlanDailySends is the plan's daily send cap when it has one.
	PlanDailySends *int   `json:"plan_daily_sends,omitempty"`
	PlanName       string `json:"plan_name,omitempty"`
	// Paid is false for a free workspace, whose path to more mailboxes is a
	// plan rather than a request.
	Paid bool `json:"paid"`
	// PendingRequest is the open limit-increase request for mailboxes, if any.
	PendingRequest *LimitIncreaseRequest `json:"pending_request,omitempty"`
}

// CanAdd reports whether n more mailboxes fit.
func (a *MailboxAllowance) CanAdd(n int) bool {
	if a == nil || a.Allowance == nil {
		return true
	}
	return a.Used+n <= *a.Allowance
}

// LimitRequestStatus mirrors the postgres enum from migration 000046.
type LimitRequestStatus string

const (
	LimitRequestStatusPending   LimitRequestStatus = "pending"
	LimitRequestStatusApproved  LimitRequestStatus = "approved"
	LimitRequestStatusRejected  LimitRequestStatus = "rejected"
	LimitRequestStatusCancelled LimitRequestStatus = "cancelled"
)

// LimitIncreaseRequest is one row of the queue. Approving translates
// the row into a write on organization_limit_overrides — same path the
// admin override editor uses, so the audit story is unified.
type LimitIncreaseRequest struct {
	ID               uuid.UUID          `json:"id"`
	OrganizationID   uuid.UUID          `json:"organization_id"`
	Field            string             `json:"field"`
	CurrentEffective int                `json:"current_effective"`
	Requested        int                `json:"requested"`
	Reason           string             `json:"reason"`
	Status           LimitRequestStatus `json:"status"`
	SubmittedBy      uuid.UUID          `json:"submitted_by"`
	SubmittedAt      time.Time          `json:"submitted_at"`
	ReviewedBy       *uuid.UUID         `json:"reviewed_by,omitempty"`
	ReviewedAt       *time.Time         `json:"reviewed_at,omitempty"`
	ReviewNotes      string             `json:"review_notes"`

	// Joined data — populated by admin queries.
	Organization    *Organization `json:"organization,omitempty"`
	SubmittedByUser *User         `json:"submitted_by_user,omitempty"`
}

// CreateLimitIncreaseRequest is what the dashboard sends. Field must
// match one of the OrganizationLimits keys; the service rejects unknown
// fields and refuses Requested values that aren't strictly greater than
// the current effective limit.
type CreateLimitIncreaseRequest struct {
	Field     string `json:"field" binding:"required"`
	Requested int    `json:"requested" binding:"required,min=1"`
	Reason    string `json:"reason" binding:"required,min=1,max=2000"`
}

// ReviewLimitRequestBody is what the admin sends to approve/reject. The
// approve handler writes the corresponding override; reject just stamps
// the row.
type ReviewLimitRequestBody struct {
	Notes string `json:"notes"`
}
