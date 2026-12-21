package models

import "github.com/google/uuid"

// Each nonempty reply is the exact copy authorized for that category.
type InboxReplyRules struct {
	OtherConversations bool       `json:"other_conversations,omitempty"`
	Interested         string     `json:"interested,omitempty"`
	Details            string     `json:"details,omitempty"`
	Meeting            string     `json:"meeting,omitempty"`
	BookingURL         string     `json:"booking_url,omitempty"`
	PipelineID         *uuid.UUID `json:"pipeline_id,omitempty"`
	StageID            *uuid.UUID `json:"stage_id,omitempty"`
}

func (r InboxReplyRules) Active() bool {
	return r.Interested != "" || r.Details != "" || r.Meeting != ""
}

func (r InboxReplyRules) Body(category string) string {
	switch category {
	case "interested":
		return r.Interested
	case "details":
		return r.Details
	case "meeting":
		if r.Meeting != "" && r.BookingURL != "" {
			return r.Meeting + "\n\n" + r.BookingURL
		}
	}
	return ""
}

func (r InboxReplyRules) CanAuthorize(m *OrganizationMember) bool {
	if m == nil || m.AcceptedAt == nil || m.IsRestricted() || !m.HasPermission(PermManageSettings|PermUseAI|PermAccessUnibox) {
		return false
	}
	return r.StageID == nil || m.HasPermission(PermManageContacts|PermViewContacts)
}

func (r InboxReplyRules) HasStage(p *Pipeline) bool {
	if p == nil || p.External != nil || r.PipelineID == nil || r.StageID == nil || p.ID != *r.PipelineID {
		return false
	}
	for _, stage := range p.Stages {
		if stage.ID == *r.StageID && !stage.Closed {
			return true
		}
	}
	return false
}
