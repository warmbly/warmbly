package repository

import (
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
)

func TestSenderVerificationRouting(t *testing.T) {
	target := uuid.New()
	for _, tc := range []struct {
		field, class string
		match        bool
	}{
		{"reply_verification", "sender_verification", true},
		{"reply_verification", "auto_reply", false},
		{"reply_verification", "out_of_office", false},
		{"reply_automated", "sender_verification", false},
		{"reply_automated", "auto_reply", true},
		{"reply_automated", "out_of_office", true},
		{"replied", "sender_verification", false},
		{"reply_positive", "sender_verification", false},
		{"reply_negative", "sender_verification", false},
		{"reply_neutral", "sender_verification", false},
	} {
		t.Run(tc.field+"/"+tc.class, func(t *testing.T) {
			branch := models.Branch{TargetSequenceID: &target, Conditions: []models.BranchCondition{{Field: tc.field, Operator: "ever"}}}
			bc := models.BranchConditions{Branches: []models.Branch{branch}}
			if xerr := validateBranchConditions(&bc); (xerr != nil) != (tc.field == "reply_verification") {
				t.Fatalf("unexpected branch write validation for %s: %v", tc.field, xerr)
			}
			progress := CampaignContactProgress{ReplyClass: tc.class}
			now := time.Now()
			state, _ := evaluateBranchState(&branch, &progress, now, now)
			if (state == BranchMatch) != tc.match {
				t.Errorf("scheduled match = %v", state)
			}
			match, to, instant := MatchInstantBranchTarget(&bc, &progress, "reply")
			if match != tc.match || match && (!instant || to == nil || *to != target || !branchHasPositiveReplyCondition(&branch)) {
				t.Errorf("instant route = %t %v %t", match, to, instant)
			}
		})
	}
}
