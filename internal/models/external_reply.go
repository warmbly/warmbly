package models

import (
	"time"

	"github.com/google/uuid"
)

type ExternalReply struct {
	ID         uuid.UUID `json:"id"`
	Source     string    `json:"source"`
	Note       string    `json:"note,omitempty"`
	StopScope  string    `json:"stop_scope"`
	RecordedBy string    `json:"recorded_by"`
	RecordedAt time.Time `json:"recorded_at"`
}

type ExternalReplyInput struct {
	Source    string `json:"source"`
	Note      string `json:"note"`
	StopScope string `json:"stop_scope"`
}

type ExternalReplyChange struct {
	OrganizationID, CampaignID, UserID uuid.UUID
	ContactIDs                         []uuid.UUID
	Input                              ExternalReplyInput
	UndoID                             *uuid.UUID
	Restricted                         bool
}
