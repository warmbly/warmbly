package advanced

import (
	"context"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/inboxtag"
	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

func TestRecordedIntentFollowsTheVerdict(t *testing.T) {
	for _, tc := range []struct {
		verdict replyclassify.Result
		want    models.ReplyIntentType
		decided bool
	}{
		{replyclassify.Result{Class: replyclassify.ClassPositive, Source: replyclassify.SourceModel}, models.ReplyIntentPositive, true},
		{replyclassify.Result{Class: replyclassify.ClassNegative, Source: replyclassify.SourceModel}, models.ReplyIntentNegative, true},
		{replyclassify.Result{Class: replyclassify.ClassUnsubscribe, Source: replyclassify.SourceLexicon}, models.ReplyIntentNegative, true},
		{replyclassify.Result{Class: replyclassify.ClassNeutral, Source: replyclassify.SourceModel}, models.ReplyIntentNeutral, true},
		{replyclassify.Result{Class: replyclassify.ClassOutOfOffice, Source: replyclassify.SourceHeader}, models.ReplyIntentOutOfOffice, true},
		{replyclassify.Result{Class: replyclassify.ClassAutoReply, Source: replyclassify.SourceHeader}, models.ReplyIntentAutomated, true},
		{replyclassify.Result{Class: replyclassify.ClassSenderVerification, Source: replyclassify.SourceHeader}, models.ReplyIntentAutomated, true},
		// The tagger was unsure: neutral, never the keyword list's guess.
		{replyclassify.Result{Class: replyclassify.ClassUnknown, Source: replyclassify.SourceModel}, models.ReplyIntentNeutral, true},
		{replyclassify.Result{Class: replyclassify.ClassUnknown}, "", false},
		{replyclassify.Result{}, "", false},
	} {
		got, _, decided := verdictIntent(tc.verdict)
		if got != tc.want || decided != tc.decided {
			t.Errorf("%s from %q: got %q decided=%v, want %q decided=%v", tc.verdict.Class, tc.verdict.Source, got, decided, tc.want, tc.decided)
		}
	}
}

func TestPricingQuestionIsNotRecordedFromKeywords(t *testing.T) {
	// A reply TypeSafe read as a pricing request; the default keyword list
	// alone would have called it a question.
	verdict := replyclassify.Result{Class: replyclassify.ClassPositive, Confidence: 0.91, Source: replyclassify.SourceModel}
	intent, conf, decided := verdictIntent(verdict)
	if !decided || intent != models.ReplyIntentPositive || conf != 0.91 {
		t.Fatalf("got %q %.2f decided=%v", intent, conf, decided)
	}
	if kw, _ := classifyReply("What's your pricing? Can you send more info?", models.DefaultAdvancedOutreachSettings().ReplyIntent); kw == intent {
		t.Fatalf("keyword list already agrees (%q); the case no longer guards anything", kw)
	}
}

// A pricing question the English keywords read as "not looking" is counted,
// recorded and sent to webhooks as the tagger read it.
func TestProcessIncomingReplyRecordsTheTaggerVerdictEverywhere(t *testing.T) {
	for _, tc := range []struct {
		name       string
		stored     *repository.InboxTagResult
		noCampaign bool
		body       string
		wantClass  string
		wantIntent string
		wantStored string
	}{
		{
			name:       "pricing request",
			stored:     &repository.InboxTagResult{Kind: inboxtag.KindHumanReply, KindConfidence: 1, Intent: inboxtag.IntentWantsPricing, IntentConfidence: 0.92},
			wantClass:  replyclassify.ClassPositive,
			wantIntent: string(models.ReplyIntentPositive),
			wantStored: inboxtag.IntentWantsPricing,
		},
		{
			name:       "opt-out past the preview",
			stored:     &repository.InboxTagResult{Kind: inboxtag.KindHumanReply, KindConfidence: 1, Intent: inboxtag.IntentWantsPricing, IntentConfidence: 0.92},
			body:       "How much is it? Not looking to spend a lot, send details. " + strings.Repeat("We compared a few vendors last quarter and kept notes. ", 5) + "Actually, please remove me from your list.",
			wantClass:  replyclassify.ClassUnsubscribe,
			wantIntent: string(models.ReplyIntentNegative),
			wantStored: inboxtag.IntentOptOut,
		},
		{
			name:       "contact writing in with no campaign",
			stored:     &repository.InboxTagResult{Kind: inboxtag.KindHumanReply, KindConfidence: 1, Intent: inboxtag.IntentWantsPricing, IntentConfidence: 0.92},
			noCampaign: true,
			wantIntent: string(models.ReplyIntentPositive),
		},
		{
			name:       "unsure verdict is unclassified, not a keyword guess",
			stored:     &repository.InboxTagResult{Kind: inboxtag.KindHumanReply, KindConfidence: 1, Intent: inboxtag.IntentWantsInfo, IntentConfidence: 0.48, NeedsReview: true, ReviewReason: "intent"},
			wantClass:  replyclassify.ClassUnknown,
			wantIntent: string(models.ReplyIntentNeutral),
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			orgID, accountID, contactID := uuid.New(), uuid.New(), uuid.New()
			lead := "lead" + "@" + "prospect.test"
			account := &models.Email{ID: accountID, OrganizationID: &orgID, Email: "sender" + "@" + "warmbly.test"}
			service, progress := newIncomingReplyService(account, &models.Contact{ID: contactID, Email: lead}, contactID)
			store := verdictStore{res: tc.stored}
			service.inboxTags = store
			if tc.noCampaign {
				service.taskRepo = incomingReplyTaskRepo{}
			}
			// An opt-out suppresses the sender and clears the contact's flag.
			service.repo = &optOutAdvancedRepo{incomingReplyAdvancedRepo: progress.advanced}
			service.contactRepo = &optOutContactRepo{incomingReplyContactRepo: service.contactRepo.(incomingReplyContactRepo)}
			replyclassify.SetTypedClassifier(inboxtag.ReplyClassifier(nil, store))
			t.Cleanup(func() { replyclassify.SetTypedClassifier(nil) })
			events := &capturedEvents{}
			service.dispatcher = events

			xerr := service.ProcessIncomingReply(context.Background(), accountID, &models.EmailMessageStoreData{
				ID:        uuid.New(),
				EmailID:   accountID,
				MessageID: "<reply-1" + "@" + "prospect.test>",
				Folder:    models.FolderInbox,
				FromAddr:  []string{"Lead <" + lead + ">"},
				ToAddr:    []string{account.Email},
				InReplyTo: []string{"<step-1" + "@" + "warmbly.test>"},
				Subject:   "Re: Hello",
				Snippet:   "How much is it? Not looking to spend a lot, send details.",
				BodyText:  tc.body,
			})
			if xerr != nil {
				t.Fatal(xerr)
			}
			if progress.class != tc.wantClass {
				t.Errorf("reply_class = %q, want %q", progress.class, tc.wantClass)
			}
			if progress.intent != tc.wantStored {
				t.Errorf("reply_intent = %q, want %q", progress.intent, tc.wantStored)
			}
			reply := events.data[models.WebhookEventCampaignReplyReceived]
			if reply == nil {
				t.Fatal("no campaign.reply_received event")
			}
			if reply["intent"] != tc.wantIntent {
				t.Errorf("webhook intent = %v, want %q", reply["intent"], tc.wantIntent)
			}
		})
	}
}

func TestProcessIncomingReplySenderVerificationIsAutomatedAndExposesLink(t *testing.T) {
	orgID, accountID, contactID := uuid.New(), uuid.New(), uuid.New()
	lead := "lead@prospect.test"
	account := &models.Email{ID: accountID, OrganizationID: &orgID, Email: "sender@warmbly.test"}
	service, progress := newIncomingReplyService(account, &models.Contact{ID: contactID, Email: lead}, contactID)
	service.repo = &optOutAdvancedRepo{incomingReplyAdvancedRepo: progress.advanced}
	service.contactRepo = &optOutContactRepo{incomingReplyContactRepo: service.contactRepo.(incomingReplyContactRepo)}
	events := &capturedEvents{}
	service.dispatcher = events
	id := uuid.New()
	service.inboxTags = verdictStore{res: &repository.InboxTagResult{Kind: inboxtag.KindSenderVerification, KindConfidence: 1}}

	xerr := service.ProcessIncomingReply(context.Background(), accountID, &models.EmailMessageStoreData{
		ID:        id,
		EmailID:   accountID,
		MessageID: "<notice@example.org>",
		Folder:    models.FolderInbox,
		Flags:     []string{"X-Mailinblack:invitation", "Auto-Submitted:auto-replied"},
		FromAddr:  []string{"Mailinblack <antispam@mailinblack.com>"},
		ToAddr:    []string{account.Email},
		InReplyTo: []string{"<step-1@warmbly.test>"},
		Subject:   "Demande d'authentification",
		Snippet:   "Votre email est en attente.",
		BodyText:  "Votre email est en attente. Cliquez pour prouver que vous êtes humain : https://protect.mailinblack.com/invitation?token=abc123",
	})
	if xerr != nil {
		t.Fatal(xerr)
	}
	if progress.verificationID != id || progress.completed != 1 {
		t.Fatalf("verification %s, completed %d", progress.verificationID, progress.completed)
	}
	if progress.replied != 0 {
		t.Errorf("RecordEmailReplied called %d times, want 0 (sender_verification must not count as a human reply)", progress.replied)
	}
	if progress.class != replyclassify.ClassSenderVerification {
		t.Errorf("reply_class = %q, want %q", progress.class, replyclassify.ClassSenderVerification)
	}
	reply := events.data[models.WebhookEventCampaignReplyReceived]
	if reply == nil {
		t.Fatal("no campaign.reply_received event")
	}
	if reply["intent"] != string(models.ReplyIntentAutomated) {
		t.Errorf("webhook intent = %v, want %q", reply["intent"], models.ReplyIntentAutomated)
	}
	if reply["reply_class"] != replyclassify.ClassSenderVerification {
		t.Errorf("webhook reply_class = %v, want %q", reply["reply_class"], replyclassify.ClassSenderVerification)
	}
	if reply["verification_provider"] != replyclassify.VerificationProviderMailinblack {
		t.Errorf("webhook verification_provider = %v, want %q", reply["verification_provider"], replyclassify.VerificationProviderMailinblack)
	}
	if reply["verification_url"] != "https://protect.mailinblack.com/invitation?token=abc123" {
		t.Errorf("webhook verification_url = %v", reply["verification_url"])
	}
	if events.data[models.WebhookEventInboxReplyReceived] != nil {
		t.Errorf("inbox.reply_received should not fire for automated sender_verification")
	}
}

func TestVerificationHoldPrecedesReplyCompletion(t *testing.T) {
	for _, tc := range []struct {
		name         string
		fail, repair bool
	}{
		{"offline without reply automations", false, false},
		{"failed hold leaves the claim retryable", true, false},
		{"repair reads the stored verdict", false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			org, contact := uuid.New(), uuid.New()
			account := &models.Email{ID: uuid.New(), OrganizationID: &org, Email: "sender@example.org"}
			s, progress := newIncomingReplyService(account, &models.Contact{ID: contact, Email: "recipient@example.org"}, contact)
			progress.advanced.intentOff = true
			if tc.fail {
				progress.verificationErr = context.DeadlineExceeded
			}
			msg := &models.EmailMessageStoreData{ID: uuid.New(), EmailID: account.ID, Folder: models.FolderInbox,
				MessageID: "<challenge@example.org>", FromAddr: []string{"relay@challenge.example.org"}, ToAddr: []string{account.Email},
				InReplyTo: []string{"<step@example.org>"}, Flags: []string{"Auto-Submitted:auto-replied"},
				VerificationText: replyclassify.VerificationText("", `<a href="https://verify.example.org/challenge?id=42">確認</a>`)}
			if tc.repair {
				msg.VerificationText = ""
				msg.VerificationPending = new(true)
			}
			err := s.ProcessIncomingReply(t.Context(), account.ID, msg)
			if (err != nil) != tc.fail || progress.verificationID != msg.ID || progress.replied != 0 {
				t.Fatalf("hold=%v, replied=%d, error=%v", progress.verificationID, progress.replied, err)
			}
			if tc.fail {
				if progress.completed != 0 {
					t.Fatal("failed hold completed the reply")
				}
			} else if progress.completed != 1 || progress.class != replyclassify.ClassSenderVerification {
				t.Fatalf("completed=%d, class=%q", progress.completed, progress.class)
			}
		})
	}
}

type queuedVerificationUniboxRepo struct {
	repository.UniboxRepository
	accountID uuid.UUID
	messageID uuid.UUID
	calls     int
	err       error
}

func (r *queuedVerificationUniboxRepo) QueueSenderVerification(_ context.Context, accountID, id uuid.UUID) error {
	r.calls++
	r.accountID, r.messageID = accountID, id
	return r.err
}

func TestProcessIncomingReplyVerificationQueuesUniboxWhenNotOwnedByLead(t *testing.T) {
	for _, tc := range []struct {
		name       string
		recipients []string
		fromAddr   string
		copies     []models.CampaignLeadCC
		queueErr   error
	}{
		{
			name:       "multi-recipient original send queues without holding lead",
			recipients: []string{"recipient@example.org", "colleague@example.org"},
			fromAddr:   "relay@challenge.example.org",
		},
		{
			name:       "copied sender queues without holding lead",
			recipients: []string{"recipient@example.org"},
			fromAddr:   "cc@example.org",
			copies:     []models.CampaignLeadCC{{Email: "cc@example.org"}},
		},
		{
			name:       "empty send recipients queues without holding lead",
			recipients: nil,
			fromAddr:   "relay@challenge.example.org",
		},
		{
			name:       "queue failure leaves reply claim retryable",
			recipients: []string{"recipient@example.org", "colleague@example.org"},
			fromAddr:   "relay@challenge.example.org",
			queueErr:   context.DeadlineExceeded,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			org, contact := uuid.New(), uuid.New()
			account := &models.Email{ID: uuid.New(), OrganizationID: &org, Email: "sender@example.org"}
			s, progress := newIncomingReplyService(account, &models.Contact{ID: contact, Email: "recipient@example.org"}, contact)
			progress.advanced.intentOff = true
			progress.copies = tc.copies
			taskRepo := s.taskRepo.(incomingReplyTaskRepo)
			taskRepo.task.SendRecipients = tc.recipients
			s.taskRepo = taskRepo
			queueRepo := &queuedVerificationUniboxRepo{err: tc.queueErr}
			s.uniboxRepo = queueRepo

			msg := &models.EmailMessageStoreData{
				ID:               uuid.New(),
				EmailID:          account.ID,
				Folder:           models.FolderInbox,
				MessageID:        "<challenge@example.org>",
				FromAddr:         []string{tc.fromAddr},
				ToAddr:           []string{account.Email},
				InReplyTo:        []string{"<step@example.org>"},
				Flags:            []string{"X-Sender-Verification:required"},
				VerificationText: replyclassify.VerificationText("", `<a href="https://verify.example.org/challenge?id=42">Verify</a>`),
			}

			err := s.ProcessIncomingReply(t.Context(), account.ID, msg)
			if (err != nil) != (tc.queueErr != nil) {
				t.Fatalf("ProcessIncomingReply() err = %v, wantErr=%v", err, tc.queueErr != nil)
			}
			if progress.verificationID != uuid.Nil {
				t.Errorf("HoldForVerification called for %s, want not called", progress.verificationID)
			}
			if queueRepo.calls != 1 || queueRepo.accountID != account.ID || queueRepo.messageID != msg.ID {
				t.Errorf("QueueSenderVerification calls=%d account=%s msg=%s", queueRepo.calls, queueRepo.accountID, queueRepo.messageID)
			}
			if tc.queueErr != nil {
				if progress.completed != 0 {
					t.Errorf("completed = %d, want 0 when QueueSenderVerification fails", progress.completed)
				}
			} else if progress.completed != 1 || progress.replied != 0 {
				t.Errorf("completed=%d replied=%d, want 1 and 0", progress.completed, progress.replied)
			}
		})
	}
}
