package controlplane

import (
	"net/mail"
	"regexp"
	"strings"

	"github.com/warmbly/warmbly/internal/models"
)

// QualityInput is the exact content a reviewer is deciding on. It is evaluated
// after rendering, so placeholders, names and links are the ones the recipient
// would receive.
type QualityInput struct {
	Subject             string
	BodyText            string
	BodyHTML            string
	ArtifactURL         string
	FromName            string
	ReplyTo             string
	Recipient           string
	Verification        string
	RequireVerification bool
	Suppressed          bool
	SuppressionReason   string
	SkipQuality         bool
	// SkipOptOutCheck leaves the in-body opt-out rule to the send path, which
	// appends the campaign's footer after this content is frozen.
	SkipOptOutCheck bool
	// Rules overrides the default deterministic gate for this campaign.
	Rules *QualityRules
	// VerificationOverridden records that a scoped risk override is active.
	// It can soften a risky/unknown verdict but never a confirmed invalid one.
	VerificationOverridden bool
}

var (
	placeholderDouble  = regexp.MustCompile(`\{\{\s*([A-Za-z0-9_.\- ]{1,60})\s*\}\}`)
	placeholderSingle  = regexp.MustCompile(`(^|[^{])\{\s*([A-Za-z0-9_.\- ]{1,60})\s*\}`)
	placeholderBracket = regexp.MustCompile(`\[\s*([A-Z][A-Za-z0-9_.\- ]{0,50})\s*\]`)
	unsafeScheme       = regexp.MustCompile(`(?i)\b(?:javascript|data|vbscript)\s*:`)
	unsafeHTML         = regexp.MustCompile(`(?i)<\s*script\b|on\w+\s*=|javascript\s*:`)
	optOut             = regexp.MustCompile(`(?i)if (this|that) (isn'?t|is not) (useful|relevant|for you)|say (so|the word)|unsubscribe|opt[- ]?out|won'?t follow up|happy to stop|no follow[- ]?up`)
	rateOK             = regexp.MustCompile(`(?i)\b(?:bounce|conversion|error|open|click[- ]?through|response|success|failure) rates?\b`)
	money              = regexp.MustCompile(`(?i)[$€£¥₹]|\b(?:usd|eur|gbp)\b|\bper[- ]hour\b|/\s*hr\b|/\s*hour\b|\bhourly\b|\bprice[sd]?\b|\bpricing\b|\bquote[sd]?\b|\bbudget[s]?\b|\bfees?\b|\bretainer\b`)
	roleAddress        = regexp.MustCompile(`(?i)^(admin|billing|compliance|contact|hello|help|info|mailer-daemon|marketing|no-?reply|postmaster|privacy|sales|security|spam|support|team|webmaster)@`)
)

var aiTells = []string{
	"i hope this finds you well", "i hope this email finds you",
	"i came across your post", "i noticed your post", "i stumbled upon",
	"delve", "leverage", "elevate", "seamless", "game-changer", "game changer",
	"in today's fast-paced", "in today’s fast-paced", "i'd be happy to",
	"i’d be happy to", "don't hesitate", "don’t hesitate", "feel free to reach out",
	"as an ai", "unlock", "supercharge", "cutting-edge", "cutting edge",
	"robust solution", "tailored solutions", "streamline your",
	"take your business to the next level", "synergy",
}

// RunQuality applies the deterministic gate. It never calls a model; the judge
// is a separate result on the same run.
func RunQuality(in QualityInput) *models.ControlPlaneQualityRun {
	if in.SkipQuality {
		return &models.ControlPlaneQualityRun{QualityState: models.ControlPlaneQualityPassed, JudgeState: models.ControlPlaneJudgeSkipped}
	}
	rules := DefaultQualityRules()
	if in.Rules != nil {
		rules = *in.Rules
	}
	findings := []models.ControlPlaneQualityFinding{}
	add := func(code, severity, message string) {
		findings = append(findings, models.ControlPlaneQualityFinding{Code: code, Severity: severity, Message: message})
	}

	if strings.TrimSpace(in.Subject) == "" {
		add("MISSING_SUBJECT", "block", "Subject is required.")
	}
	if strings.TrimSpace(in.BodyText) == "" {
		add("MISSING_BODY", "block", "Body text is required.")
	}
	for field, value := range map[string]string{"subject": in.Subject, "from_name": in.FromName, "reply_to": in.ReplyTo} {
		if strings.ContainsAny(value, "\r\n") {
			add("HEADER_INJECTION", "block", "CR/LF is not allowed in "+field+".")
		}
	}
	if !validEmail(in.Recipient) {
		add("INVALID_RECIPIENT", "block", "Recipient address is not a valid email address.")
	}
	if in.Suppressed {
		msg := "Recipient is suppressed and cannot be contacted."
		if in.SuppressionReason != "" {
			msg += " " + in.SuppressionReason
		}
		add("RECIPIENT_SUPPRESSED", "block", msg)
	}
	if in.RequireVerification {
		verification := strings.ToLower(strings.TrimSpace(in.Verification))
		switch {
		case verification == "valid":
		case verification == "invalid":
			add("RECIPIENT_VERIFICATION_FAILED", "block", "Recipient verification is "+in.Verification+".")
		case in.VerificationOverridden:
			add("RECIPIENT_VERIFICATION_OVERRIDE", "warn", "Recipient has an active risk override.")
		case verification == "unknown" || verification == "":
			add("RECIPIENT_VERIFICATION_UNKNOWN", "warn", "Recipient has not been verified.")
		default:
			add("RECIPIENT_VERIFICATION_FAILED", "block", "Recipient verification is "+in.Verification+".")
		}
	}

	if rules.BlockPlaceholders {
		for _, text := range []string{in.Subject, in.BodyText} {
			for _, match := range placeholderDouble.FindAllString(text, -1) {
				if strings.Contains(strings.ToLower(match), "artifact_link") && in.ArtifactURL != "" {
					continue
				}
				add("UNRESOLVED_PLACEHOLDER", "block", "Unresolved placeholder: "+match)
			}
			for _, groups := range placeholderSingle.FindAllStringSubmatch(text, -1) {
				if groups[1] == "{" {
					continue
				}
				add("UNRESOLVED_PLACEHOLDER", "block", "Unresolved placeholder: "+strings.TrimSpace(groups[2]))
			}
			for _, match := range placeholderBracket.FindAllString(text, -1) {
				add("UNRESOLVED_PLACEHOLDER", "block", "Unresolved placeholder: "+match)
			}
		}
	}
	if in.ArtifactURL != "" {
		if !strings.HasPrefix(strings.ToLower(in.ArtifactURL), "http://") && !strings.HasPrefix(strings.ToLower(in.ArtifactURL), "https://") {
			add("INVALID_ARTIFACT_URL", "block", "Artifact URL must use http(s).")
		} else if strings.HasPrefix(strings.ToLower(in.ArtifactURL), "http://") {
			add("INSECURE_LINK", "warn", "Artifact URL uses plain HTTP.")
		}
	}
	if rules.BlockUnsafeHTML && (unsafeScheme.MatchString(in.Subject) || unsafeScheme.MatchString(in.BodyText) || (in.BodyHTML != "" && unsafeHTML.MatchString(in.BodyHTML))) {
		add("UNSAFE_HTML", "block", "Unsafe link scheme or HTML construct detected.")
	}
	if rules.RequireOptOut && !in.SkipOptOutCheck && !optOut.MatchString(in.BodyText) {
		add("MISSING_OPTOUT_LINE", "block", "Email must include a polite opt-out or no-follow-up line.")
	}
	if rules.BlockMoney && money.MatchString(rateOK.ReplaceAllString(in.BodyText, " ")) {
		add("MONEY_IN_FIRST_CONTACT", "block", "No prices, rates, budgets, or fee language in first contact.")
	}
	lower := strings.ToLower(in.Subject + "\n" + in.BodyText)
	if rules.WarnAITells {
		for _, phrase := range aiTells {
			if strings.Contains(lower, phrase) {
				add("AI_TELL", "warn", "AI-sounding phrase: "+phrase)
			}
		}
	}
	if strings.Count(in.BodyText, "?") > 2 {
		add("TOO_MANY_CTAS", "warn", "Too many question marks in one first-contact email.")
	}
	if rules.MaxWords > 0 && len(strings.Fields(in.BodyText)) > rules.MaxWords {
		add("EMAIL_TOO_LONG", "warn", "Keep first-contact email under the campaign's word limit.")
	}
	if rules.MaxSubjectWords > 0 && len(strings.Fields(in.Subject)) > rules.MaxSubjectWords {
		add("SUBJECT_TOO_LONG", "warn", "Keep the subject under the campaign's word limit.")
	}
	if rules.WarnRoleAddress && roleAddress.MatchString(in.Recipient) {
		add("ROLE_ADDRESS", "warn", "This is a role address; confirm it is appropriate for this campaign.")
	}
	if len(in.BodyText) > 20_000 {
		add("BODY_TOO_LONG", "warn", "Body is unusually long.")
	}

	state := models.ControlPlaneQualityPassed
	for _, f := range findings {
		if f.Severity == "block" {
			state = models.ControlPlaneQualityBlocked
			break
		}
		if f.Severity == "warn" {
			state = models.ControlPlaneQualityWarned
		}
	}
	return &models.ControlPlaneQualityRun{QualityState: state, Findings: findings, JudgeState: models.ControlPlaneJudgeSkipped}
}

func validEmail(value string) bool {
	value = strings.TrimSpace(value)
	if value == "" || strings.ContainsAny(value, " \t\r\n") {
		return false
	}
	addr, err := mail.ParseAddress(value)
	if err != nil || addr.Address != value {
		return false
	}
	at := strings.LastIndex(value, "@")
	return at > 0 && at < len(value)-1 && strings.Contains(value[at+1:], ".")
}
