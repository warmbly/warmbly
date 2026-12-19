package inboxtag

import (
	"context"
	"encoding/json"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/repository"
)

// DraftGate answers whether a reply is worth a paid draft, from the stored
// verdict: no credits on a closed reply, a one-line ack or a legal threat.
type DraftGate struct {
	repo repository.InboxTagRepository
}

func NewDraftGate(repo repository.InboxTagRepository) *DraftGate {
	return &DraftGate{repo: repo}
}

// ShouldDraft reports whether to draft, and the reason when not. A message
// with no stored verdict is drafted: the gate only ever declines on evidence.
func (g *DraftGate) ShouldDraft(ctx context.Context, orgID uuid.UUID, messageID string) (bool, string) {
	if g == nil || g.repo == nil || messageID == "" {
		return true, ""
	}
	stored, err := g.repo.GetByMessageID(ctx, orgID, messageID)
	if err != nil {
		return false, "The reply classification could not be checked."
	}
	if stored == nil {
		return true, ""
	}
	return DraftDecision(stored)
}

// DraftDecision is the pure half, so the rules can be tested against a row.
func DraftDecision(r *repository.InboxTagResult) (bool, string) {
	var answers map[string]Answer
	if len(r.Answers) > 0 {
		_ = json.Unmarshal(r.Answers, &answers)
	}
	// A review flag can reflect an uncertain intent even when these signals are clear.
	switch {
	case answers[SigLegalThreat].Noul >= Yes:
		return false, "Possible legal threat. Review this message personally."
	case r.Intent == IntentOptOut || answers[SigRequestsRemoval].Noul >= Yes:
		return false, "The sender asked to stop receiving email."
	case r.Intent == IntentNotInterested || (r.IntentConfidence >= ConfFloor && IsClosedIntent(r.Intent)):
		return false, "The sender closed the conversation."
	case r.KindConfidence >= ConfFloor && r.Kind != KindHumanReply:
		return false, "This message is not a personal reply."
	}
	if a, ok := answers[ScoreReplyEffort]; ok {
		// Older score answers carry only the point estimate.
		if a.Probabilities["0"] >= 0.5 || (len(a.Probabilities) == 0 && a.Score == 0) {
			return false, "This looks like an acknowledgement."
		}
	}
	return true, ""
}
