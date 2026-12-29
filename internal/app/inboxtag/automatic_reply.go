package inboxtag

import (
	"encoding/json"
	"slices"

	"github.com/warmbly/warmbly/internal/repository"
)

// Automatic replies require positive evidence on both decisions and explicit safety answers.
func AutomaticReplyCategory(t *repository.InboxTagResult) string {
	if t == nil || t.Kind != KindHumanReply || t.NeedsReview || t.KindConfidence < Strong || t.IntentConfidence < Strong ||
		slices.Contains(t.Actions, ActionHold) || slices.Contains(t.Actions, ActionStop) || slices.Contains(t.Actions, ActionSuppress) {
		return ""
	}
	if ok, _ := DraftDecision(t); !ok {
		return ""
	}
	var a map[string]Answer
	if json.Unmarshal(t.Answers, &a) != nil {
		return ""
	}
	for _, key := range []string{SigLegalThreat, SigHostileTone, SigRequestsRemoval, SigMentionsPricing, SigNeedsHumanJudgement,
		SigNamesAnotherContact, SigOffersSomethingBack, SigContainsSchedulingLnk, SigMentionsTimeline} {
		if signal, ok := a[key]; !ok || signal.Type != QuestionNoul || signal.Noul >= 1-Yes {
			return ""
		}
	}
	switch t.Intent {
	case IntentAgreed, IntentWantsInfo:
	default:
		return ""
	}
	ask := a[SigAsksForCall]
	if ask.Type != QuestionNoul {
		return ""
	}
	if ask.Noul >= Strong {
		return "meeting"
	}
	if ask.Noul >= 1-Yes {
		return ""
	}
	if t.Intent == IntentAgreed {
		return "interested"
	}
	return "details"
}
