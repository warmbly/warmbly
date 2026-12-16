package inboxtag

import (
	"slices"
	"testing"

	"github.com/warmbly/warmbly/internal/app/replyclassify"
)

func TestSenderVerificationDeterministicDecision(t *testing.T) {
	msg := Message{
		FromAddr: "antispam@mailinblack.com",
		Headers: map[string][]string{
			"X-Mailinblack":  {"invitation"},
			"Auto-Submitted": {"auto-replied"},
		},
		Subject:  "Demande d'authentification",
		BodyText: "Votre email est en attente. Cliquez ici pour valider : https://protect.mailinblack.com/invitation?token=abc",
	}

	facts := deterministicFacts(msg, []string{"fr", "en"})
	if facts.DeterministicKind != KindSenderVerification {
		t.Fatalf("DeterministicKind = %q, want %q", facts.DeterministicKind, KindSenderVerification)
	}
	if facts.VerificationProvider != replyclassify.VerificationProviderMailinblack {
		t.Errorf("VerificationProvider = %q, want %q", facts.VerificationProvider, replyclassify.VerificationProviderMailinblack)
	}
	if facts.VerificationURL != "https://protect.mailinblack.com/invitation?token=abc" {
		t.Errorf("VerificationURL = %q", facts.VerificationURL)
	}

	d := Decide(nil, facts)
	if d.Kind != KindSenderVerification {
		t.Fatalf("Kind = %q, want %q", d.Kind, KindSenderVerification)
	}
	if !IsAutomatedKind(d.Kind) {
		t.Errorf("IsAutomatedKind(%q) = false, want true", d.Kind)
	}
	if !d.KeepInInbox || d.Automated() {
		t.Errorf("KeepInInbox = false, want the challenge left in the inbox")
	}
	if !slices.Contains(d.Labels, "Verify sender") {
		t.Errorf("Labels = %v, want to contain %q", d.Labels, "Verify sender")
	}
	if d.VerificationURL != "https://protect.mailinblack.com/invitation?token=abc" {
		t.Errorf("Decision.VerificationURL = %q", d.VerificationURL)
	}
	if got := ReplyClassFor(d.Kind, d.Intent); got != replyclassify.ClassSenderVerification {
		t.Errorf("ReplyClassFor(%q, %q) = %q, want %q", d.Kind, d.Intent, got, replyclassify.ClassSenderVerification)
	}
}

func TestSenderVerificationSanitizesUnsafeFactsURL(t *testing.T) {
	d := Decide(nil, Facts{
		DeterministicKind:    KindSenderVerification,
		VerificationProvider: replyclassify.VerificationProviderUnknown,
		VerificationURL:      "javascript:alert(1)",
	})
	if d.VerificationURL != "" {
		t.Errorf("VerificationURL = %q, want empty string for unsafe scheme", d.VerificationURL)
	}
}

func TestVerificationQuestionSharesTheSentimentCall(t *testing.T) {
	asker := &countingAsker{resp: Response{Answers: map[string]Answer{
		KindSenderVerification: {Choice: "yes", Confidence: 0.91},
		"sentiment":            {Choice: "positive", Confidence: 0.99},
	}}}
	replyclassify.SetTypedClassifier(ReplyClassifier(asker, nil))
	t.Cleanup(func() { replyclassify.SetTypedClassifier(nil) })
	in := replyclassify.Input{BodyText: "Your email is awaiting verification."}
	if r := replyclassify.Classify(in); r.Class != KindSenderVerification || asker.questions != 2 || asker.calls != 1 {
		t.Fatalf("verdict %+v, calls %d, questions %d", r, asker.calls, asker.questions)
	}
	asker.resp.Answers[KindSenderVerification] = Answer{Choice: "no", Confidence: 1}
	if got := replyclassify.Classify(in).Class; got != replyclassify.ClassPositive {
		t.Fatalf("declined verification left %q", got)
	}
}

func TestAmbiguousAutomaticVerification(t *testing.T) {
	for _, tc := range []struct {
		confidence float64
		kind       string
	}{
		{0.91, KindSenderVerification}, {0.4, KindAutoReplyOOO},
	} {
		asker := &countingAsker{resp: Response{Answers: map[string]Answer{KindSenderVerification: {Choice: "yes", Confidence: tc.confidence}}}}
		svc := newService(t, asker, &fakeRepo{})
		msg := inboundMessage()
		msg.Headers = map[string][]string{"Auto-Submitted": {"auto-replied"}}
		msg.BodyText = "Your message is awaiting verification."
		d, err := svc.Classify(t.Context(), msg)
		if err != nil || d.Kind != tc.kind || d.KeepInInbox != (tc.kind == KindSenderVerification) || asker.calls != 1 {
			t.Errorf("confidence %v produced %q after %d calls: %v", tc.confidence, d.Kind, asker.calls, err)
		}
	}
}
