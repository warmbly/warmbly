package models

import (
	"strings"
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

// UniboxAttachmentObjectKey is where a unibox attachment's bytes live. The
// name is opaque: the filename stays on the row, so no character a person
// gives a file (such as "..") ever reaches the key the broker checks.
func UniboxAttachmentObjectKey(orgID uuid.UUID) string {
	return uniboxAttachmentOrgPrefix(orgID) + uuid.NewString()
}

func uniboxAttachmentOrgPrefix(orgID uuid.UUID) string {
	return UniboxAttachmentKeyPrefix + orgID.String() + "/"
}

// UniboxAttachmentKeyOwnedBy reports whether key names an object under
// orgID's own unibox attachment prefix. A row's key is data (an import can
// carry any string), so a send or an export reads the object only when this holds.
func UniboxAttachmentKeyOwnedBy(key string, orgID uuid.UUID) bool {
	rest, ok := strings.CutPrefix(key, uniboxAttachmentOrgPrefix(orgID))
	return ok && rest != "" && !strings.Contains(rest, "/") && !strings.Contains(rest, "..")
}

// OwnedBy reports whether the row's object sits under orgID's own prefix.
func (a UniboxAttachment) OwnedBy(orgID uuid.UUID) bool {
	return a.OrganizationID == orgID && UniboxAttachmentKeyOwnedBy(a.S3Key, orgID)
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
