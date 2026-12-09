package models

import (
	"time"

	"github.com/google/uuid"
)

// CampaignAttachment is the metadata + ownership record for an email
// attachment. The binary itself lives in object storage at S3Key.
type CampaignAttachment struct {
	ID         uuid.UUID  `json:"id"`
	CampaignID uuid.UUID  `json:"campaign_id"`
	SequenceID *uuid.UUID `json:"step_id,omitempty"`
	UserID     uuid.UUID  `json:"user_id"`
	Filename   string     `json:"filename"`
	Size       int64      `json:"size"`
	MimeType   string     `json:"mime_type"`
	S3Key      string     `json:"s3_key"`
	CreatedAt  time.Time  `json:"created_at"`
}

// AttachmentObjectKey is where an attachment's bytes live in object storage.
// Upload and duplicate both write keys through this so the layout stays one.
func AttachmentObjectKey(campaignID uuid.UUID, filename string) string {
	return "attachments/" + campaignID.String() + "/" + uuid.NewString() + "-" + filename
}

// UniboxAttachment is a file the organization uploaded to attach to a unibox
// reply or agent draft. The bytes live in object storage at S3Key.
type UniboxAttachment struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"-"`
	UserID         *uuid.UUID `json:"-"`
	Filename       string     `json:"filename"`
	Size           int64      `json:"size"`
	MimeType       string     `json:"mime_type"`
	S3Key          string     `json:"-"`
	CreatedAt      time.Time  `json:"created_at"`
}

// MaxUniboxAttachments bounds how many files one reply or draft carries.
const MaxUniboxAttachments = 5

// UniboxAttachmentKeyPrefix is the private object prefix unibox attachments
// live under, as unibox-attachments/<orgID>/<name>. It is separate from the
// campaign-scoped attachments/<campaignID>/ prefix so each prefix names one owner.
const UniboxAttachmentKeyPrefix = "unibox-attachments/"

// UniboxAttachmentObjectKey is where a unibox attachment's bytes live.
func UniboxAttachmentObjectKey(orgID uuid.UUID, filename string) string {
	return UniboxAttachmentKeyPrefix + orgID.String() + "/" + uuid.NewString() + "-" + filename
}

// Ref is the reference the send pipeline carries for this file.
func (a UniboxAttachment) Ref() AttachmentRef {
	return AttachmentRef{S3Key: a.S3Key, Filename: a.Filename, MimeType: a.MimeType}
}

// AttachmentRef is the lightweight reference carried through the send pipeline
// (backend → Kafka → worker). The worker fetches the bytes from S3 by key.
type AttachmentRef struct {
	S3Key    string `json:"s3_key"`
	Filename string `json:"filename"`
	MimeType string `json:"mime_type"`
}
