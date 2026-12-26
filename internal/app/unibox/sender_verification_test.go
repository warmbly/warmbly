package unibox

import (
	"context"
	"encoding/base64"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
	"github.com/warmbly/warmbly/internal/repository"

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

type fakeVerificationRepo struct {
	repository.UniboxRepository
	gotLimit   int
	resolveErr error
}

func (f *fakeVerificationRepo) PendingVerifications(_ context.Context, _ uuid.UUID, _ []uuid.UUID, _ time.Time, _ uuid.UUID, limit int) (*models.MailSearchResult, error) {
	f.gotLimit = limit
	return &models.MailSearchResult{Data: []models.EmailMessageStoreDataPreview{}}, nil
}

func (f *fakeVerificationRepo) ResolveVerification(_ context.Context, _, _ uuid.UUID) (*uuid.UUID, bool, error) {
	return nil, false, f.resolveErr
}

func TestUniboxServicePendingAndResolveVerifications(t *testing.T) {
	repo := &fakeVerificationRepo{}
	svc := &uniboxService{uniboxRepository: repo}
	orgID := uuid.New()

	if _, xerr := svc.PendingVerifications(t.Context(), orgID, nil, "not-a-cursor", 10); xerr == nil || xerr.Code != errx.BadRequest {
		t.Fatalf("malformed cursor err = %v, want BadRequest", xerr)
	}

	nilIDPayload := time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC).Format(time.RFC3339Nano) + "|" + uuid.Nil.String()
	nilIDCursor := "t1_" + base64.RawURLEncoding.EncodeToString([]byte(nilIDPayload))
	if _, xerr := svc.PendingVerifications(t.Context(), orgID, nil, nilIDCursor, 10); xerr == nil || xerr.Code != errx.BadRequest {
		t.Fatalf("zero-UUID cursor err = %v, want BadRequest", xerr)
	}

	if _, xerr := svc.PendingVerifications(t.Context(), orgID, nil, "", LimitMax+50); xerr != nil {
		t.Fatalf("PendingVerifications(over max) err = %v", xerr)
	}
	if repo.gotLimit != LimitMax {
		t.Errorf("clamped limit = %d, want %d", repo.gotLimit, LimitMax)
	}

	if _, xerr := svc.PendingVerifications(t.Context(), orgID, nil, "", 0); xerr != nil {
		t.Fatalf("PendingVerifications(below min) err = %v", xerr)
	}
	if repo.gotLimit != DefaultLimit {
		t.Errorf("default limit = %d, want %d", repo.gotLimit, DefaultLimit)
	}

	repo.resolveErr = repository.ErrEmailNotFound
	if _, _, xerr := svc.ResolveVerification(t.Context(), orgID, uuid.New()); xerr == nil || xerr.Code != errx.NotFound {
		t.Fatalf("ResolveVerification(not found) err = %v, want NotFound", xerr)
	}
}
