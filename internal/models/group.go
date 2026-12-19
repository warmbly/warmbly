package models

import (
	"time"

	"github.com/google/uuid"
)

// Follow-up labels and the delay before each can be due.
const (
	LabelNeedsReply = "Needs reply"
	LabelFollowUp   = "Follow up"
	LabelGoneQuiet  = "Gone quiet"
	OurCourtDays    = 2
	FollowUpDueDays = 5
	GoingColdDays   = 10
)

type Group struct {
	ID uuid.UUID `json:"id"`

	Title        string `json:"title"`
	Color        string `json:"color"`
	Position     int32  `json:"position"`
	ClearOnReply *bool  `json:"clear_on_reply,omitempty"`

	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

type GroupUpdate struct {
	ClearOnReply *bool   `json:"clear_on_reply,omitempty"`
	Title        *string `json:"title"`
	Color        *string `json:"color"`
}

type GroupCreate struct {
	ClearOnReply *bool  `json:"clear_on_reply,omitempty"`
	Title        string `json:"title"`
	Color        string `json:"color"`
}

type GroupType string

const Tags GroupType = "tags"
const Categories GroupType = "categories"
const Folders GroupType = "folders"
