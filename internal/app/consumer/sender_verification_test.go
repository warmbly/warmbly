package jobs

import (
	"context"
	"testing"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/models"
)

func TestInboxEmailReceivedPayloadSenderVerification(t *testing.T) {
	inbox := &pubsub.EmailInboxEvent{
		EmailAccountID: "acct-1",
		MessageID:      "<msg-1@mailinblack.com>",
		ThreadID:       "thr-1",
		Subject:        "Demande d'authentification",
		From:           "antispam@mailinblack.com",
	}
	msg := &models.EmailMessageStoreData{
		Folder:   models.FolderInbox,
		Flags:    []string{"X-Mailinblack:invitation"},
		FromAddr: []string{"antispam@mailinblack.com"},
		Subject:  "Demande d'authentification",
		BodyText: "Votre email est en attente. https://protect.mailinblack.com/invitation?token=tok1",
	}

	got := inboxEmailReceivedPayload(inbox, verificationForArrival(msg))
	if got["classification"] != replyclassify.ClassSenderVerification {
		t.Errorf("classification = %v, want %q", got["classification"], replyclassify.ClassSenderVerification)
	}
	if got["verification_provider"] != replyclassify.VerificationProviderMailinblack {
		t.Errorf("verification_provider = %v, want %q", got["verification_provider"], replyclassify.VerificationProviderMailinblack)
	}
	if got["verification_url"] != "https://protect.mailinblack.com/invitation?token=tok1" {
		t.Errorf("verification_url = %v", got["verification_url"])
	}
}

func TestInboxEmailReceivedPayloadIgnoresOutboundAndHumanReplies(t *testing.T) {
	inbox := &pubsub.EmailInboxEvent{
		EmailAccountID: "acct-1",
		MessageID:      "<msg-2@example.com>",
		ThreadID:       "thr-2",
		Subject:        "Re: Hello",
		From:           "alice@example.com",
	}

	sent := &models.EmailMessageStoreData{
		Folder:   models.FolderSent,
		Flags:    []string{"X-Mailinblack:invitation"},
		FromAddr: []string{"antispam@mailinblack.com"},
		Subject:  "Demande d'authentification",
		BodyText: "Votre email est en attente. https://protect.mailinblack.com/invitation?token=tok1",
	}
	if got := inboxEmailReceivedPayload(inbox, verificationForArrival(sent)); got["classification"] != nil {
		t.Errorf("sent folder should not carry classification, got %v", got["classification"])
	}

	human := &models.EmailMessageStoreData{
		Folder:   models.FolderInbox,
		FromAddr: []string{"alice@example.com"},
		Subject:  "Re: Hello",
		BodyText: "Sure, let's talk tomorrow.",
	}
	if got := inboxEmailReceivedPayload(inbox, verificationForArrival(human)); got["classification"] != nil {
		t.Errorf("human reply should not carry classification, got %v", got["classification"])
	}
}

type verificationInbox struct {
	newEmailInboxRepo
	queued uuid.UUID
	err    error
}

func (r *verificationInbox) QueueSenderVerification(_ context.Context, _, id uuid.UUID) error {
	r.queued = id
	return r.err
}

func TestVerificationArrivalWithoutTagger(t *testing.T) {
	inbox := &verificationInbox{}
	s := &JobsService{UniboxRepository: inbox, EmailRepository: newEmailAccountRepo{}}
	event := &models.JobEventNewEmail{UserID: uuid.New(), Message: &models.EmailMessageStoreData{
		ID: uuid.New(), EmailID: uuid.New(), Folder: models.FolderInbox, FromAddr: []string{"relay@antispam9.example.org"},
		VerificationText: replyclassify.VerificationText("", `<a href="https://mail.example.org/verify?id=6">確認</a>`),
	}}
	if err := s.HandleNewEmail(t.Context(), event); err != nil || inbox.queued != event.Message.ID {
		t.Fatalf("queued %s with error %v", inbox.queued, err)
	}
	inbox.err = context.DeadlineExceeded
	if err := s.HandleNewEmail(t.Context(), event); err == nil {
		t.Fatal("failed queue write acknowledged")
	}
	event.Message.Folder = models.FolderSent
	if err := s.HandleNewEmail(t.Context(), event); err != nil {
		t.Fatal("sent mail reached queue")
	}
}
