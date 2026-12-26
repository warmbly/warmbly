package replyclassify

import (
	"net/url"
	"regexp"
	"strings"

	"github.com/warmbly/warmbly/internal/pkg/freemail"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
)

const (
	VerificationProviderMailinblack = "mailinblack"
	VerificationProviderAltospam    = "altospam"
	VerificationProviderBoxbe       = "boxbe"
	VerificationProviderSpamArrest  = "spamarrest"
	VerificationProviderCleanmail   = "cleanmail"
	VerificationProviderUnknown     = ""

	VerificationReasonHeader  = "header"
	VerificationReasonSender  = "sender"
	VerificationReasonLink    = "link"
	VerificationReasonWording = "wording"
)

type SenderVerification struct {
	Provider string
	URL      string
	Reason   string
	At       bool // The optional model can decide a candidate without a reason.
}

var (
	gatewayLabel     = regexp.MustCompile(`^(?:anti-?spam|spamcontrol|challenge|invitations?|quarant(?:ine|aine)|postauth|sender-?verification)\d*(?:-[a-z0-9]+)?$`)
	inheritedSubject = regexp.MustCompile(`^(?:re|fw|fwd|aw|sv|tr|答复|回复|转发)\s*[:：]`)
	heldMail         = regexp.MustCompile(
		`your (?:e-?mail|message) (?:is |has been |was )?(?:being )?(?:held|blocked|pending|awaiting)\b` +
			`|(?:votre (?:e-?mail|message|courriel)|su (?:correo|mensaje)|seu e-?mail|sua mensagem|il tuo messaggio).{0,30}(?:en attente|en espera|in attesa|retid|bloqu)` +
			`|ihre (?:e-mail|nachricht).{0,30}zuruckgehalten|[您你]的[郵邮]件.{0,12}(?:暂扣|拦截|待验证|暫扣|攔截|待驗證)`)
	deliveryRequest = regexp.MustCompile(
		`(?:deliver|release|allow|unlock) (?:my|your|this) (?:e-?mail|message)\b|sender verification required|add yourself to my guest list` +
			`|delivr(?:er|e) (?:mon|votre) (?:e-?mail|message)|votre (?:e-?mail|message) soit transmis|(?:su mensaje|su correo) sea entregado` +
			`|absender-verifizierung|liberar (?:meu|seu) e-?mail|[发發]件人[验驗][证證]`)
	humanProof = regexp.MustCompile(
		`\b(?:verify|confirm|prove|validate|demonstrate) (?:that )?you(?: are|'re) (?:a )?(?:human|real person|not a (?:robot|bot))\b` +
			`|\b(?:verifi|confirm|conferm|prouv|bestatig|valid|comprov|bevestig)\w*\b.{0,42}\b(?:humain|humano|umano|mensch|mens|pas un robot|kein roboter|no es un robot|nao e um robo)\b` +
			`|(?:确认|验证|確認|驗證).{0,8}(?:不是机器人|不是機器人|是真人|发件人身份|發件人身分)`)
	directRequestPrefix = regexp.MustCompile(`(?:^|[.!?。！？,\n]\s*)(?:please |kindly |bitte |veuillez |por favor[, ]+|请|請)?$`)
	confirmAction       = regexp.MustCompile(`\b(?:verif\w*|confirm\w*|conferm\w*|valid\w*|authentif\w*|bestatig\w*|freigeb\w*|click|cliqu\w*)\b`)
)

// VerificationOf never promotes a system report or failed delivery to a challenge.
func VerificationOf(in Input) (SenderVerification, bool) {
	h := newHeaderLookup(in.Headers)
	if IsSystemReport(in) || isDeliveryFailure(h, strings.ToLower(strings.TrimSpace(in.Subject)), in.Languages) ||
		strings.Contains(strings.ToLower(h.first("Content-Type")), "multipart/report") {
		return SenderVerification{}, false
	}
	body := in.verificationBody()
	link := verificationLink(body)
	text := foldAccents(verificationWording(body))
	// A reply often inherits the subject of the original notice.
	subject := foldAccents(in.Subject)
	if inheritedSubject.MatchString(subject) || (text == "" && link == "") {
		subject = ""
	}
	local, host, _ := strings.Cut(strings.ToLower(mailhdr.Bare(h.first("From"))), "@")
	label, _, _ := strings.Cut(host, ".")
	gateway := host != "" && (gatewayLabel.MatchString(label) || (!freemail.IsDomain(host) && gatewayLabel.MatchString(local)))
	held := heldMail.MatchString(text) || heldMail.MatchString(subject)
	request := deliveryRequest.MatchString(text) || deliveryRequest.MatchString(subject)
	direct := humanProof.FindStringIndex(text)
	proof := direct != nil
	sv := SenderVerification{URL: link, At: held || request || proof}
	hasChallengeHeader := challengeHeader(h)
	switch {
	case (sv.At || gateway || hasChallengeHeader) && IsOptOut(subject, text):
		return SenderVerification{}, false
	case hasChallengeHeader:
		sv.Reason = VerificationReasonHeader
	case gateway && (link != "" || request || proof):
		sv.Reason = VerificationReasonSender
	case !sv.At:
		return sv, false
	case link != "" && (held || request || proof && directRequestPrefix.MatchString(text[:direct[0]])):
		sv.Reason = VerificationReasonLink
	case held && (proof || request && confirmAction.MatchString(text)):
		sv.Reason = VerificationReasonWording
	}
	sv.Provider = verificationProvider(h, host, subject+" "+text, link)
	return sv, sv.Reason != ""
}

func challengeHeader(h headerLookup) bool {
	for _, name := range []string{"X-Challenge-Response", "X-Sender-Verification", "X-TMDA"} {
		switch strings.ToLower(h.first(name)) {
		case "challenge", "challenge-hold", "invitation", "verify", "verification", "confirmation-request", "required", "pending", "yes", "1", "true":
			return true
		}
	}
	return false
}

// A provider label never decides the classification.
func verificationProvider(h headerLookup, host, text, link string) string {
	if h.has("X-MIB") || h.has("X-MIB-Id") || h.has("X-Mailinblack-Id") {
		return VerificationProviderMailinblack
	}
	if h.has("X-Boxbe-Notice") {
		return VerificationProviderBoxbe
	}
	var linkHost string
	if u, err := url.Parse(link); err == nil {
		linkHost = strings.ToLower(u.Hostname())
	}
	for _, p := range []string{VerificationProviderAltospam, VerificationProviderBoxbe, VerificationProviderSpamArrest, VerificationProviderCleanmail, VerificationProviderMailinblack} {
		if h.has("X-"+p) || strings.Contains("."+host+".", "."+p+".") || strings.Contains("."+linkHost+".", "."+p+".") || strings.Contains(text, p) {
			return p
		}
	}
	return VerificationProviderUnknown
}
