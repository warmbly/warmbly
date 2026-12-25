package replyclassify

import (
	"context"
	"strings"
	"testing"
)

func TestDetectSenderVerification(t *testing.T) {
	tests := []struct {
		name         string
		in           Input
		wantMatch    bool
		wantProvider string
		wantURL      string
	}{
		{
			name: "Mailinblack French challenge via header and plain link",
			in: Input{
				Headers: map[string][]string{
					"From":           {"antispam@mailinblack.com"},
					"X-Mailinblack":  {"invitation"},
					"Auto-Submitted": {"auto-replied"},
				},
				Subject:  "Demande d'authentification / Authentication request",
				BodyText: "Votre email est en attente. Veuillez cliquer sur le lien suivant pour prouver que vous êtes humain : https://protect.mailinblack.com/invitation?token=abc123",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderMailinblack,
			wantURL:      "https://protect.mailinblack.com/invitation?token=abc123",
		},
		{
			name: "Mailinblack HTML-only verification button skips marketing homepage",
			in: Input{
				Headers: map[string][]string{
					"From": {"Recipient <antispam@mailinblack.fr>"},
				},
				Subject:  "Re: Proposition",
				BodyText: "Votre message est en attente de validation. Cliquez sur le bouton ci-dessous.",
				BodyHTML: `<p>Votre message est en attente.</p>
					<a href="https://protect.mailinblack.com/a1/verify?id=xyz-987&amp;lang=fr">Je ne suis pas un robot</a>
					<footer><a href="https://www.mailinblack.com/">Mailinblack</a></footer>`,
			},
			wantMatch:    true,
			wantProvider: VerificationProviderMailinblack,
			wantURL:      "https://protect.mailinblack.com/a1/verify?id=xyz-987&lang=fr",
		},
		{
			name: "Mailinblack hosted instance with only the X-MIB header",
			in: Input{
				Headers: map[string][]string{
					"From":  {"Recipient <relay@antispam5.example.org>"},
					"X-MIB": {"fixture-only"},
				},
				Subject:  "Re: Example",
				BodyText: "Délivrer mon email https://antispam5.example.org/invitation?lang=fr&id=42",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderMailinblack,
			wantURL:      "https://antispam5.example.org/invitation?lang=fr&id=42",
		},
		{
			name: "Altospam challenge header",
			in: Input{
				Headers: map[string][]string{
					"From":       {"noreply@altospam.com"},
					"X-Altospam": {"challenge-hold"},
				},
				Subject:  "Validation de votre email",
				BodyText: "Pour que votre email soit transmis, validez votre adresse : https://auth.altospam.com/confirm?key=998877",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderAltospam,
			wantURL:      "https://auth.altospam.com/confirm?key=998877",
		},
		{
			name: "Boxbe dedicated notice header",
			in: Input{
				Headers: map[string][]string{
					"From":           {"notices@boxbe.com"},
					"X-Boxbe-Notice": {"1"},
				},
				Subject:  "Please add yourself to my guest list",
				BodyText: "Boxbe is protecting my inbox. Click here to add you to my guest list: https://www.boxbe.com/confirmation?tc=12345",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderBoxbe,
			wantURL:      "https://www.boxbe.com/confirmation?tc=12345",
		},
		{
			name: "SpamArrest sender domain and verification link",
			in: Input{
				Headers: map[string][]string{
					"From": {"verify@spamarrest.com"},
				},
				Subject:  "Re: Quick question",
				BodyText: "Your email is being held until you verify that you are a real person: https://spamarrest.com/a1?id=556677",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderSpamArrest,
			wantURL:      "https://spamarrest.com/a1?id=556677",
		},
		{
			name: "Cleanmail domain challenge",
			in: Input{
				Headers: map[string][]string{
					"From": {"challenge@cleanmail.ch"},
				},
				Subject:  "Absender-Verifizierung",
				BodyText: "Ihre E-Mail wurde zurückgehalten. Bitte bestätigen Sie, dass Sie ein Mensch sind: https://verify.cleanmail.ch/release?token=de123",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderCleanmail,
			wantURL:      "https://verify.cleanmail.ch/release?token=de123",
		},
		{
			name: "Unknown vendor held notice",
			in: Input{
				Headers: map[string][]string{
					"From":           {"antispam@corp.example"},
					"Auto-Submitted": {"auto-replied"},
				},
				Subject:  "Sender verification required",
				BodyText: "Your message is being held until you verify you are human at https://gateway.corp.example/verify?ticket=42.",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderUnknown,
			wantURL:      "https://gateway.corp.example/verify?ticket=42",
		},
		{
			name: "Spanish gateway nobody enumerates",
			in: Input{
				Headers: map[string][]string{
					"From": {"Desafío <desafio@mail-filtro.empresa.es>"},
				},
				Subject:  "Su correo está en espera",
				BodyText: "Antes de que su mensaje sea entregado, confirme que es humano: https://seguro.empresa.es/verificar?id=77",
			},
			wantMatch:    true,
			wantProvider: VerificationProviderUnknown,
			wantURL:      "https://seguro.empresa.es/verificar?id=77",
		},
		{
			name: "English welcome autoresponder is not a challenge",
			in: Input{
				Headers: map[string][]string{
					"From":           {"welcome@company.example"},
					"Auto-Submitted": {"auto-replied"},
				},
				Subject:  "Welcome aboard",
				BodyText: "Thanks for signing up. Your first email could not be delivered. Click here to read the guide.",
			},
			wantMatch: false,
		},
		{
			name: "Benign Altospam clean header on human reply is NOT sender verification",
			in: Input{
				Headers: map[string][]string{
					"From":       {"alice@prospect.example"},
					"X-Altospam": {"clean"},
				},
				Subject:  "Re: Intro",
				BodyText: "Thanks! Let's confirm Tuesday at 10am.",
			},
			wantMatch: false,
		},
		{
			name: "Human reply quoting an earlier Mailinblack challenge is NOT sender verification",
			in: Input{
				Headers: map[string][]string{
					"From": {"alice@prospect.example"},
				},
				Subject: "Re: Intro",
				BodyText: "Sounds great, let's confirm Tuesday at 2pm.\n\n" +
					"On Mon, Jan 1, 2026 at 9:00 AM antispam@mailinblack.com wrote:\n" +
					"> Votre email est en attente. https://protect.mailinblack.com/invitation?token=old",
				BodyHTML: `<p>Sounds great, let's confirm Tuesday at 2pm.</p>
					<div class="gmail_quote">
						<blockquote>Votre email est en attente. <a href="https://protect.mailinblack.com/invitation?token=old">Verify</a></blockquote>
					</div>`,
			},
			wantMatch: false,
		},
		{
			name: "Delivery failure bounce is NOT sender verification",
			in: Input{
				Headers: map[string][]string{
					"From":         {"MAILER-DAEMON@mx.example"},
					"Content-Type": {"multipart/report; report-type=delivery-status"},
				},
				Subject:  "Undelivered Mail Returned to Sender",
				BodyText: "Your message could not be delivered. 550 5.1.1 User unknown.",
			},
			wantMatch: false,
		},
		{
			name: "Human discussing spam filters is NOT sender verification",
			in: Input{
				Headers: map[string][]string{
					"From": {"bob@company.example"},
				},
				Subject:  "Re: Security stack",
				BodyText: "We use an anti-spam filter internally, happy to talk next week.",
			},
			wantMatch: false,
		},
		{
			name: "Human mentioning a captcha is NOT sender verification",
			in: Input{
				Headers: map[string][]string{
					"From": {"bob@company.example"},
				},
				Subject:  "Re: Demo",
				BodyText: "Sure, send me the link. You will have a captcha, just pick the traffic light tiles.",
			},
			wantMatch: false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := VerificationOf(tc.in)
			if ok != tc.wantMatch {
				t.Fatalf("VerificationOf() ok = %v (got %+v), want %v", ok, got, tc.wantMatch)
			}
			if !tc.wantMatch {
				return
			}
			if got.Provider != tc.wantProvider {
				t.Errorf("Provider = %q, want %q", got.Provider, tc.wantProvider)
			}
			if got.URL != tc.wantURL {
				t.Errorf("URL = %q, want %q", got.URL, tc.wantURL)
			}
		})
	}
}

func TestClassifyOfflineKeepsTheLink(t *testing.T) {
	res := ClassifyOffline(Input{
		Headers: map[string][]string{
			"From":           {"antispam@mailinblack.com"},
			"Auto-Submitted": {"auto-replied"},
			"Precedence":     {"auto_reply"},
		},
		Subject:  "Demande d'authentification",
		BodyText: "Votre email est en attente. Confirmer que vous êtes humain : https://protect.mailinblack.com/invitation?token=tok1",
	})
	if res.Class != ClassSenderVerification || res.VerificationURL == "" {
		t.Fatalf("offline %+v, want a challenge with its link", res)
	}
}

func TestClassifySenderVerificationPrecedesGenericAutoReply(t *testing.T) {
	res := Classify(Input{
		Headers: map[string][]string{
			"From":           {"antispam@mailinblack.com"},
			"Auto-Submitted": {"auto-replied"},
			"Precedence":     {"auto_reply"},
		},
		Subject:  "Demande d'authentification",
		BodyText: "Votre email est en attente. Confirmer que vous êtes humain : https://protect.mailinblack.com/invitation?token=tok1",
	})
	if res.Class != ClassSenderVerification {
		t.Fatalf("Class = %q, want %q", res.Class, ClassSenderVerification)
	}
	if res.Source != SourceHeader {
		t.Errorf("Source = %q, want %q", res.Source, SourceHeader)
	}
	if !IsAutomated(res.Class) {
		t.Errorf("IsAutomated(%q) = false, want true", res.Class)
	}
	if res.VerificationProvider != VerificationProviderMailinblack {
		t.Errorf("VerificationProvider = %q, want %q", res.VerificationProvider, VerificationProviderMailinblack)
	}
	if res.VerificationURL != "https://protect.mailinblack.com/invitation?token=tok1" {
		t.Errorf("VerificationURL = %q", res.VerificationURL)
	}
}

func TestSanitizeVerificationURL(t *testing.T) {
	tests := []struct {
		name string
		raw  string
		want string
	}{
		{"valid https", "https://protect.mailinblack.com/invitation?token=abc", "https://protect.mailinblack.com/invitation?token=abc"},
		{"valid http strips punctuation", "<http://auth.altospam.com/verify?id=1>.", "http://auth.altospam.com/verify?id=1"},
		{"international host", "https://例子.中国/verify?id=2", "https://xn--fsqu00a.xn--fiqs8s/verify?id=2"},
		{"reject javascript scheme", "javascript:alert(1)", ""},
		{"reject data scheme", "data:text/html,<script>alert(1)</script>", ""},
		{"reject mailto scheme", "mailto:verify@example.com", ""},
		{"reject ftp scheme", "ftp://files.example.com/verify", ""},
		{"reject embedded credentials", "https://user:pass@protect.mailinblack.com/verify", ""},
		{"reject localhost", "http://localhost/verify", ""},
		{"reject dot-local", "https://gateway.local/verify", ""},
		{"reject loopback ipv4", "http://127.0.0.1/verify", ""},
		{"reject private ipv4", "http://10.0.0.5/verify", ""},
		{"reject metadata ipv4", "http://169.254.169.254/latest/meta-data/", ""},
		{"reject ipv6 loopback", "http://[::1]/verify", ""},
		{"reject ipv4-mapped ipv6 loopback", "http://[::ffff:127.0.0.1]/verify", ""},
		{"reject control chars", "https://protect.mailinblack.com/verify\r\nX-Injected: 1", ""},
		{"reject too long", "https://protect.mailinblack.com/" + strings.Repeat("a", maxVerificationURLLen), ""},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := SanitizeVerificationURL(tc.raw); got != tc.want {
				t.Errorf("SanitizeVerificationURL(%q) = %q, want %q", tc.raw, got, tc.want)
			}
		})
	}
}

func TestVerificationModelGate(t *testing.T) {
	in := Input{BodyText: "Your message is awaiting verification."}
	if sv, ok := VerificationOf(in); ok || !sv.At {
		t.Fatalf("expected unproven candidate, got %+v", sv)
	}
	calls := 0
	SetModelClassifier(func(_ context.Context, prompt, user string) (string, error) {
		calls++
		if !strings.Contains(prompt, ClassSenderVerification) || !strings.Contains(user, in.BodyText) {
			t.Fatal("missing verification question or body")
		}
		return ClassSenderVerification, nil
	})
	t.Cleanup(func() { SetModelClassifier(nil) })
	if r := ClassifyKnown(t.Context(), in); r.Class == ClassSenderVerification || calls != 0 {
		t.Fatal("closed gate asked the model")
	}
	if r := Classify(in); r.Class != ClassSenderVerification || r.Source != SourceModel || calls != 1 {
		t.Fatalf("got %+v after %d calls", r, calls)
	}
	SetTypedClassifier(func(context.Context, Input, func() bool) (Result, bool) {
		return Result{Class: ClassNeutral, Source: SourceModel}, true
	})
	t.Cleanup(func() { SetTypedClassifier(nil) })
	if r := Classify(in); r.Class != ClassNeutral || calls != 1 {
		t.Fatal("ignored stored verdict")
	}
}

func TestVerificationEvidence(t *testing.T) {
	for _, body := range []string{
		"Thanks, I can confirm the order is pending verification.",
		"Can you confirm when the human resources team is back? We're waiting.",
		"Our spam filter asks you to verify you are human. Here is our guide https://example.org/help",
		"Your account is pending verification. https://example.org/verify?id=2",
		"Welcome! Please confirm your email address: https://example.org/confirm?id=123",
		"Danke! Ihre Nachricht wurde nicht zugestellt.",
		"Thanks for your email. Please confirm Tuesday, I'm still waiting.",
		"Sure.\n> Your message is held. Verify you are human: https://example.org/verify",
	} {
		in := Input{Headers: map[string][]string{"From": {"Someone <alice@example.org>"}}, BodyText: body}
		if sv, ok := VerificationOf(in); ok {
			t.Errorf("%q matched %+v", body, sv)
		}
	}
	for _, marker := range []string{"<blockquote>", "<blockquote><blockquote></blockquote>", "<div class=gmail_quote>", "<div id=divRplyFwdMsg>", "<div class=moz-cite-prefix>", "<div>On 2026-01-03 someone@example.org wrote:</div>"} {
		in := Input{Headers: map[string][]string{"X-Challenge-Response": {"challenge"}}, BodyHTML: "<p>New notice</p>" + marker + `<a href="https://example.org/verify?token=old">Verify</a>`}
		if sv, ok := VerificationOf(in); !ok || sv.URL != "" {
			t.Errorf("%s leaked a quoted link: %+v", marker, sv)
		}
	}
	for _, ct := range []string{"multipart/report; report-type=delivery-status", "application/tlsrpt+json"} {
		in := Input{Headers: map[string][]string{"X-Challenge-Response": {"challenge"}, "Content-Type": {ct}}}
		if _, ok := VerificationOf(in); ok {
			t.Errorf("%s reported a challenge", ct)
		}
	}
	for _, raw := range []string{"https://gateway.internal/verify", "http://127.1/verify", "http://gateway.example:99999/verify", "https://bad-.example/verify", "http://0x7f.0x1/verify"} {
		if SanitizeVerificationURL(raw) != "" {
			t.Errorf("accepted %q", raw)
		}
	}
}

func TestVerificationWithoutKnownBrand(t *testing.T) {
	for _, tc := range []struct{ from, body, reason string }{
		{"notice@unknown.example", "Your message is being held until you prove you are human.", VerificationReasonWording},
		{"Sistema <relay@antispam42.example.org>", "送信者確認 https://mail.example.org/verify?id=1", VerificationReasonSender},
		{"relay@example.org", "您的邮件已被暂扣，请验证您不是机器人 https://mail.example.org/verify?id=2", VerificationReasonLink},
		{"r@challenge.example.org", "💌 https://mail.example.org/challenge?id=3", VerificationReasonSender},
		{"relay@example.org", "Confirme que você é humano https://mail.example.org/confirm?id=1", VerificationReasonLink},
		{"relay@example.org", "Conferma di essere umano https://mail.example.org/verify?id=1", VerificationReasonLink},
	} {
		sv, ok := VerificationOf(Input{Headers: map[string][]string{"From": {tc.from}}, BodyText: tc.body})
		if !ok || sv.Provider != "" || sv.Reason != tc.reason {
			t.Errorf("%s: %+v", tc.body, sv)
		}
	}
}

func TestVerificationRequiresIndependentEvidence(t *testing.T) {
	for _, tc := range []Input{
		{Headers: map[string][]string{"X-MIB": {"fixture"}, "From": {"Alice <alice@mailinblack.example.org>"}}, BodyText: "Thanks for the invitation https://example.org/invitation?id=1"},
		{Headers: map[string][]string{"From": {"challenge@gmail.com"}}, BodyText: "Here is the form https://example.org/verify?id=2"},
		{BodyText: "Our spam filter asks you to verify you are human at https://example.org/verify?id=2"},
		{BodyText: "Please unsubscribe me. Your message is held. https://example.org/verify?id=2"},
		{BodyText: "Please confirm with human resources at https://example.org/verify?id=2"},
		{Subject: "Re: Sender verification required", BodyHTML: `<p>Thanks!</p><div class="gmail_quote"><a href="https://example.org/verify?id=4">old</a></div>`},
		{Headers: map[string][]string{"Content-Type": {"multipart/report; report-type=disposition-notification"}, "X-Challenge-Response": {"required"}}},
	} {
		if r := ClassifyOffline(tc); r.Class == ClassSenderVerification || r.VerificationURL != "" {
			t.Errorf("%q became %+v", tc.BodyText, r)
		}
	}
}

func TestVerificationPrefersTheUnquotedAction(t *testing.T) {
	const destination = "https://verify.example.org/confirm?id=1&token=abc."
	in := Input{Headers: map[string][]string{"X-Sender-Verification": {"required"}}, BodyHTML: `
 <a href="https://example.org/docs/verify?id=guide">Guide</a>
 <a href="https://verify.example.org/confirm?id=1&amp;token=abc.">查看</a>
 <a href="https://example.org/unsubscribe?token=other">Preferences</a>
 <div class="gmail_quote"><a href="https://example.org/verify?id=old">Old</a></div>`}
	projection := VerificationText("", in.BodyHTML)
	if strings.Contains(projection, "id=old") || strings.Contains(projection, "token=other") {
		t.Fatal("worker retained unrelated links")
	}
	for _, input := range []Input{in, {Headers: in.Headers, VerificationText: projection}} {
		sv, ok := VerificationOf(input)
		if !ok || sv.URL != destination || sv.Reason != VerificationReasonHeader {
			t.Errorf("unexpected notice %+v", sv)
		}
	}
}

func TestClassifyGatedAutoReplyVerificationCandidate(t *testing.T) {
	in := Input{
		Headers: map[string][]string{
			"From":           {"notice@mail.example.org"},
			"Auto-Submitted": {"auto-replied"},
		},
		BodyText: "This filter asks that you prove you are human at https://verify.example.org/confirm?id=42",
	}
	if sv, ok := VerificationOf(in); ok || !sv.At || sv.URL != "https://verify.example.org/confirm?id=42" {
		t.Fatalf("expected unproven candidate with URL, got %+v ok=%v", sv, ok)
	}

	auto, _ := MachineVerdict(in)
	if auto.Class != ClassOutOfOffice {
		t.Fatalf("expected automated header verdict %q, got %+v", ClassOutOfOffice, auto)
	}

	t.Run("typed classifier", func(t *testing.T) {
		for _, tc := range []struct {
			name        string
			typedClass  string
			wantClass   string
			wantHasLink bool
		}{
			{"positive keeps automated class", ClassPositive, auto.Class, false},
			{"unknown keeps automated class", ClassUnknown, auto.Class, false},
			{"sender_verification upgrades and preserves URL", ClassSenderVerification, ClassSenderVerification, true},
		} {
			t.Run(tc.name, func(t *testing.T) {
				SetTypedClassifier(func(context.Context, Input, func() bool) (Result, bool) {
					return Result{Class: tc.typedClass, Source: SourceModel}, true
				})
				t.Cleanup(func() { SetTypedClassifier(nil) })

				got := ClassifyGated(t.Context(), in, nil)
				if got.Class != tc.wantClass {
					t.Fatalf("Class = %q, want %q (%+v)", got.Class, tc.wantClass, got)
				}
				if tc.wantHasLink && got.VerificationURL != "https://verify.example.org/confirm?id=42" {
					t.Errorf("VerificationURL = %q, want candidate URL", got.VerificationURL)
				}
				if !tc.wantHasLink && got.VerificationURL != "" {
					t.Errorf("VerificationURL = %q, want empty", got.VerificationURL)
				}
			})
		}
	})

	t.Run("model classifier", func(t *testing.T) {
		for _, tc := range []struct {
			name        string
			modelClass  string
			wantClass   string
			wantHasLink bool
		}{
			{"positive keeps automated class", ClassPositive, auto.Class, false},
			{"unknown keeps automated class", ClassUnknown, auto.Class, false},
			{"sender_verification upgrades and preserves URL", ClassSenderVerification, ClassSenderVerification, true},
		} {
			t.Run(tc.name, func(t *testing.T) {
				SetModelClassifier(func(context.Context, string, string) (string, error) {
					return tc.modelClass, nil
				})
				t.Cleanup(func() { SetModelClassifier(nil) })

				got := ClassifyGated(t.Context(), in, nil)
				if got.Class != tc.wantClass {
					t.Fatalf("Class = %q, want %q (%+v)", got.Class, tc.wantClass, got)
				}
				if tc.wantHasLink && got.VerificationURL != "https://verify.example.org/confirm?id=42" {
					t.Errorf("VerificationURL = %q, want candidate URL", got.VerificationURL)
				}
				if !tc.wantHasLink && got.VerificationURL != "" {
					t.Errorf("VerificationURL = %q, want empty", got.VerificationURL)
				}
			})
		}
	})
}

func TestVerificationRegressionFixes(t *testing.T) {
	t.Run("opt-out takes precedence over challenge header", func(t *testing.T) {
		in := Input{
			Headers:  map[string][]string{"X-Challenge-Response": {"challenge"}},
			BodyText: "Please unsubscribe me from your mailing list.",
		}
		if sv, ok := VerificationOf(in); ok || sv.At {
			t.Fatalf("opt-out with challenge header matched verification: %+v", sv)
		}
		if got := ClassifyOffline(in); got.Class != ClassUnsubscribe {
			t.Fatalf("Class = %q, want %q", got.Class, ClassUnsubscribe)
		}
	})

	t.Run("invitations subdomain matches gateway sender", func(t *testing.T) {
		in := Input{
			Headers:  map[string][]string{"From": {"Gateway <noreply@invitations.example.org>"}},
			BodyText: "Please confirm your message: https://invitations.example.org/confirm?token=abc",
		}
		sv, ok := VerificationOf(in)
		if !ok || sv.Reason != VerificationReasonSender || sv.URL != "https://invitations.example.org/confirm?token=abc" {
			t.Fatalf("unexpected verification result: %+v ok=%v", sv, ok)
		}
	})

	t.Run("comma or newline greeting satisfies direct request prefix", func(t *testing.T) {
		in := Input{
			Headers:  map[string][]string{"From": {"notice@unknown.example"}},
			BodyText: "Hello,\nYour message is being held until you prove you are human.",
		}
		if sv, ok := VerificationOf(in); !ok || sv.Reason != VerificationReasonWording {
			t.Fatalf("unexpected verification result: %+v ok=%v", sv, ok)
		}
	})

	t.Run("self-closing style, title and anchor tags do not swallow verification links", func(t *testing.T) {
		html := `<style/><title/><a/><p>Your message is held.</p><a href="https://verify.example.org/confirm?id=9">Verify</a>`
		projection := VerificationText("", html)
		if !strings.Contains(projection, "https://verify.example.org/confirm?id=9") {
			t.Fatalf("projection lost link after self-closing tags: %q", projection)
		}
	})

	t.Run("root path with message key query is extracted", func(t *testing.T) {
		in := Input{
			Headers:  map[string][]string{"X-Sender-Verification": {"required"}},
			BodyHTML: `<p>Verify your message.</p><a href="https://verify.example.org/?token=root123">Verify</a>`,
		}
		sv, ok := VerificationOf(in)
		if !ok || sv.URL != "https://verify.example.org/?token=root123" {
			t.Fatalf("unexpected verification result: %+v ok=%v", sv, ok)
		}
	})
}

func TestVerificationTextDeduplicatesAlternatives(t *testing.T) {
	t.Run("identical prose across plain and html is kept once", func(t *testing.T) {
		got := VerificationText(
			"Hi Bob, let's meet Tuesday at 10am.",
			"<p>Hi Bob,</p><p>let's meet Tuesday at 10am.</p>",
		)
		if got != "Hi Bob, let's meet Tuesday at 10am." {
			t.Fatalf("got %q, want single copy without duplication", got)
		}
	})

	t.Run("html superset with action button replaces plain copy and appends link once", func(t *testing.T) {
		got := VerificationText(
			"Your email is being held.",
			`<p>Your email is being held.</p><a href="https://verify.example.org/confirm?token=abc">Confirm</a>`,
		)
		if strings.Count(got, "Your email is being held.") != 1 {
			t.Fatalf("duplicated prose in %q", got)
		}
		if !strings.Contains(got, "<https://verify.example.org/confirm?token=abc>") {
			t.Fatalf("missing extracted link in %q", got)
		}
	})

	t.Run("distinct plain and html alternatives are both retained", func(t *testing.T) {
		got := VerificationText(
			"Please enable HTML to view this notice.",
			`<p>Votre message est en attente.</p><a href="https://verify.example.org/confirm?token=xyz">Valider</a>`,
		)
		if !strings.Contains(got, "Please enable HTML to view this notice.") || !strings.Contains(got, "Votre message est en attente.") {
			t.Fatalf("lost distinct alternative in %q", got)
		}
		if !strings.Contains(got, "<https://verify.example.org/confirm?token=xyz>") {
			t.Fatalf("missing extracted link in %q", got)
		}
	})
}
