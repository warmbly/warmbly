package tasks

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"sort"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// deliveryConfig is everything the send path applies around the frozen body.
// The approval fingerprint covers this map, so changing a signature, footer,
// tracking setting or attachment after review blocks the send instead of
// shipping something the reviewer did not see.
func deliveryConfig(account *models.Email, campaign *models.Campaign, optOut models.UnsubscribeSettings, attachments []models.AttachmentRef, cc, bcc []string, sequence *models.Sequence, threadParentID string, footerProvided bool) map[string]any {
	copies := func(values []string) []string {
		out := append([]string(nil), values...)
		sort.Strings(out)
		return out
	}
	files := make([]string, 0, len(attachments))
	for _, a := range attachments {
		files = append(files, a.S3Key+"|"+a.Filename+"|"+a.MimeType)
	}
	sort.Strings(files)
	hash := func(value string) string {
		return fmt.Sprintf("%x", sha256.Sum256([]byte(value)))
	}
	return map[string]any{
		"sender_account_id":         account.ID.String(),
		"sender_email":              account.Email,
		"from_name":                 account.Name,
		"reply_to":                  account.ReplyToHeader(),
		"signature_sync":            account.SignatureSync,
		"signature_html_sha256":     hash(account.SignatureHTML),
		"signature_plain_sha256":    hash(account.SignaturePlain),
		"text_only":                 campaign.TextOnly,
		"open_tracking":             campaign.OpenTracking,
		"link_tracking":             campaign.LinkTracking,
		"utm_tracking":              campaign.UTMTracking,
		"campaign_tracking_domain":  campaign.TrackingDomain,
		"account_tracking_domain":   account.TrackingDomain,
		"account_tracking_verified": account.TrackingDomainVerified,
		"instance_tracking_host":    config.TrackingHost(),
		"unsubscribe_mode":          string(optOut.Mode),
		"unsubscribe_text":          optOut.Text,
		"unsubscribe_link_intro":    optOut.LinkIntro,
		"unsubscribe_link_text":     optOut.LinkText,
		"footer_provided":           footerProvided,
		"attachments":               files,
		"cc":                        copies(cc),
		"bcc":                       copies(bcc),
		"thread_reply":              sequence.ThreadReply,
		"thread_parent":             threadParentID,
	}
}

func deliveryHash(cfg map[string]any) string {
	raw, err := json.Marshal(cfg)
	if err != nil {
		return ""
	}
	return fmt.Sprintf("%x", sha256.Sum256(raw))
}
