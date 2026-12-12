package wmail

import (
	"io"
	"os"
	"strings"
	"testing"

	"github.com/emersion/go-message"
	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

func TestSenderVerificationMIMEArrival(t *testing.T) {
	f, err := os.Open("../../replyclassify/testdata/mailinblack_hosted.eml")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	root, err := message.Read(f)
	if err != nil {
		t.Fatal(err)
	}
	m := &models.EmailMessageData{From: []string{root.Header.Get("From")}, MessageID: root.Header.Get("Message-ID"), Subject: root.Header.Get("Subject"), Folder: models.FolderInbox}
	for _, name := range config.InboundClassificationHeaders {
		if value := root.Header.Get(name); value != "" {
			m.Flags = append(m.Flags, name+":"+value)
		}
	}
	var plain bool
	err = root.Walk(func(_ []int, part *message.Entity, err error) error {
		if err != nil {
			return err
		}
		ct, _, _ := part.Header.ContentType()
		if ct != "text/plain" && ct != "text/html" {
			return nil
		}
		data, err := io.ReadAll(part.Body)
		if ct == "text/plain" {
			plain = true
			m.BodyPlain = string(data)
		} else {
			m.BodyHTML = string(data)
		}
		return err
	})
	if err != nil || !plain || strings.TrimSpace(m.BodyPlain) != "" || !strings.Contains(m.BodyHTML, "Délivrer mon email") {
		t.Fatalf("missing MIME alternative: %v", err)
	}
	var events []captured
	w := newTestWMail(t, models.InboxProviderSMTPIMAP, &events)
	if err := w.imapStore(t.Context(), m); err != nil {
		t.Fatal(err)
	}
	arrivals := newEmails(events)
	if len(arrivals) != 1 {
		t.Fatalf("got %d arrivals", len(arrivals))
	}
	msg := arrivals[0].Message
	headers := replyclassify.FlagHeaders(msg.Flags)
	headers["From"] = msg.FromAddr
	sv, ok := replyclassify.VerificationOf(replyclassify.Input{Headers: headers, BodyText: msg.BodyText, VerificationText: msg.VerificationText})
	if !ok || sv.Provider != "mailinblack" || headers["X-MIB"] == nil || sv.Reason != replyclassify.VerificationReasonSender || sv.URL != "https://antispam5.example.org/invitation?lang=fr&id=42&utm_medium=email" {
		t.Fatalf("arrival: %+v", sv)
	}
}
