package unibox

import (
	"testing"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/pkg/emsg"

	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/models"
)

func TestDetectSenderVerification(t *testing.T) {
	msg := &models.EmailMessage{
		Folder:    models.FolderInbox,
		From:      []string{"antispam@mailinblack.com"},
		Subject:   "Demande d'authentification",
		BodyPlain: "Votre message est en attente de validation.",
	}
	rawHTML := `<p>Votre message est en attente.</p><a href="https://protect.mailinblack.com/a1/verify?id=abc">Valider</a>`

	got := detectSenderVerification(msg, rawHTML, false)
	if got == nil {
		t.Fatal("detectSenderVerification() = nil, want non-nil")
	}
	if got.Provider != replyclassify.VerificationProviderMailinblack {
		t.Errorf("Provider = %q, want %q", got.Provider, replyclassify.VerificationProviderMailinblack)
	}
	if got.URL != "https://protect.mailinblack.com/a1/verify?id=abc" {
		t.Errorf("URL = %q", got.URL)
	}
}

func TestDetectSenderVerificationIgnoresHumanReplyQuotingGatewayHTML(t *testing.T) {
	msg := &models.EmailMessage{
		Folder:    models.FolderInbox,
		From:      []string{"alice@prospect.example"},
		Subject:   "Re: Intro",
		BodyPlain: "Happy to confirm Tuesday at 10am.",
	}
	rawHTML := `<p>Happy to confirm Tuesday at 10am.</p><blockquote><a href="https://protect.mailinblack.com/a1/verify?id=old">Valider</a></blockquote>`

	if got := detectSenderVerification(msg, rawHTML, false); got != nil {
		t.Errorf("detectSenderVerification() = %+v, want nil for human reply quoting gateway HTML", got)
	}
	if got := detectSenderVerification(nil, rawHTML, false); got != nil {
		t.Errorf("detectSenderVerification(nil) = %+v, want nil", got)
	}
}

func TestVerificationDetailUsesStoredState(t *testing.T) {
	for _, tc := range []struct {
		name, folder string
		pending      *bool
		show         bool
	}{
		{"pending with no offline proof", "inbox", new(true), true},
		{"resolved", "inbox", new(false), false},
		{"sent moved to inbox", "sent", new(true), false},
		{"draft", "drafts", new(true), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, msg := forwardService(t, &emsg.EmailBlob{HTMLBody: []byte(`<a href="https://mail.example.org/verify?id=7">Verify</a>`)})
			msg.Folder = models.FolderInbox
			msg.ProviderFolder = tc.folder
			msg.VerificationPending = tc.pending
			if !tc.show {
				msg.Flags = []string{"X-Sender-Verification:required"}
			}
			detail, err := s.Peek(t.Context(), uuid.New(), msg.ID)
			if err != nil {
				t.Fatal(err)
			}
			sv := detail.SenderVerification
			if (sv != nil) != tc.show || sv != nil && (!sv.Pending || sv.URL != "https://mail.example.org/verify?id=7") {
				t.Errorf("verification = %+v", sv)
			}
		})
	}
}

func TestVerificationDetailOmitsTruncatedLink(t *testing.T) {
	s, msg := forwardService(t, nil)
	msg.VerificationPending = new(true)
	msg.Snippet = "Your message is held. https://example.org/verify?id=part"
	detail, err := s.Peek(t.Context(), uuid.New(), msg.ID)
	if err != nil {
		t.Fatal(err)
	}
	if sv := detail.SenderVerification; sv == nil || !sv.Pending || sv.URL != "" {
		t.Errorf("preview promoted a partial link: %+v", sv)
	}
}
