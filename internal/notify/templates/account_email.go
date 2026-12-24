package templates

import (
	"bytes"
	_ "embed"
	"fmt"
	"html/template"
	"time"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

// accountEmail is every message about getting into an account: a heading, one
// line, and a code, a button or both.
type accountEmail struct {
	Subject   string
	Preheader string
	Heading   string
	Lead      string
	Code      string
	Expiry    string
	Link      string
	LinkLabel string
	// ShowLink also prints the address, for a client that drops the button.
	ShowLink bool
	Notes    []string
}

//go:embed account_email.html
var accountEmailContent string

var accountEmailTmpl = template.Must(template.New("account_email_content").Parse(accountEmailContent))

// CodeSubject leads with the code, so a notification is enough to read it.
func CodeSubject(code string) string {
	return code + " is your " + config.Brand().Name + " code"
}

func (e accountEmail) render() (string, error) {
	var buf bytes.Buffer
	if err := accountEmailTmpl.Execute(&buf, e); err != nil {
		errs.CaptureException(err)
		return "", err
	}
	return renderShell(e.Subject, buf.String(), shellOptions{Preheader: e.Preheader, Centered: true, Adaptive: true})
}

// GenerateLoginCodeHTML renders the code that confirms a password sign-in.
func GenerateLoginCodeHTML(code string, ttl time.Duration) (string, error) {
	return accountEmail{
		Subject:   CodeSubject(code),
		Preheader: "Enter it to finish signing in.",
		Heading:   "Sign in to " + config.Brand().Name,
		Lead:      "Enter this code to finish signing in.",
		Code:      code,
		Expiry:    humanExpiry(ttl),
		Notes: []string{
			"Never share this code. If you weren't signing in, someone else knows your password: reset it from the sign-in page.",
		},
	}.render()
}

// GenerateRegistrationCodeHTML renders the code that confirms a new account's address.
func GenerateRegistrationCodeHTML(code string, ttl time.Duration) (string, error) {
	return accountEmail{
		Subject:   CodeSubject(code),
		Preheader: "Enter it to finish creating your account.",
		Heading:   "Welcome to " + config.Brand().Name,
		Lead:      "Enter this code to finish creating your account.",
		Code:      code,
		Expiry:    humanExpiry(ttl),
		Notes:     []string{"If you didn't ask for this, you can safely ignore this email."},
	}.render()
}

// GenerateEmailSignInHTML renders the code and, unless link is empty, the button.
func GenerateEmailSignInHTML(code, link string, ttl time.Duration) (string, error) {
	e := accountEmail{
		Subject:   CodeSubject(code),
		Preheader: "Enter it to sign in.",
		Heading:   "Sign in to " + config.Brand().Name,
		Lead:      "Enter this code to continue.",
		Code:      code,
		Expiry:    humanExpiry(ttl),
		Notes:     []string{"Never share this code. If you didn't ask for it, you can safely ignore this email."},
	}
	if link != "" {
		e.Preheader = "Enter it to sign in, or use the button inside."
		e.Lead = "Enter this code, or use the button."
		e.Link, e.LinkLabel = link, "Sign in"
		e.Notes = []string{
			"The button only works in the browser you started in. If you didn't ask for this, you can ignore it.",
		}
	}
	return e.render()
}

// GenerateAgentCodeHTML renders the code a person reads to the AI agent that asked for it.
func GenerateAgentCodeHTML(code string, ttl time.Duration) (string, error) {
	brand := config.Brand()
	opens := "Sharing it opens a " + brand.Name + " account in your name that the agent can work in."
	if brand.TermsURL != "" {
		opens = "Sharing it opens a " + brand.Name + " account in your name, under our Terms of Service, that the agent can work in."
	}
	return accountEmail{
		Subject:   CodeSubject(code),
		Preheader: "Give it to the AI agent you are working with.",
		Heading:   "Connect your agent",
		Lead:      "Give this code to the AI agent you're working with.",
		Code:      code,
		Expiry:    humanExpiry(ttl),
		Notes:     []string{opens + " Not setting up an agent? Don't share the code, and ignore this email."},
	}.render()
}

// GenerateResetPasswordHTML takes the link's lifetime rather than quoting one,
// so the email always states the token's real expiry.
func GenerateResetPasswordHTML(firstName, url string, ttl time.Duration) (string, error) {
	return accountEmail{
		Subject:   "Reset Your Password",
		Preheader: "Use the button inside to choose a new one.",
		Heading:   "Reset your password",
		Lead:      "Choose a new password with the button below.",
		Link:      url,
		LinkLabel: "Reset password",
		ShowLink:  true,
		Notes: []string{
			"The link expires in " + humanExpiry(ttl) + ". If you didn't ask for this, you can safely ignore this email.",
		},
	}.render()
}

// humanExpiry renders a whole number of hours or minutes, which is every
// lifetime this is ever handed.
func humanExpiry(d time.Duration) string {
	plural := func(n int, unit string) string {
		if n == 1 {
			return fmt.Sprintf("1 %s", unit)
		}
		return fmt.Sprintf("%d %ss", n, unit)
	}
	if d >= time.Hour {
		return plural(int(d/time.Hour), "hour")
	}
	if d >= time.Minute {
		return plural(int(d/time.Minute), "minute")
	}
	return plural(int(d/time.Second), "second")
}
