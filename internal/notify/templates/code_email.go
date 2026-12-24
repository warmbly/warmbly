package templates

import (
	"bytes"
	"html/template"
	"time"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

// codeEmail is every message that carries a one-time code.
type codeEmail struct {
	Subject   string
	Preheader string
	Heading   string
	Lead      string
	Code      string
	Link      string
	LinkLabel string
	LinkNote  string
	Notes     []string
}

const codeEmailContent = `
<h1 style="margin:0 0 14px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-weight:600;font-size:22px;color:#0f172a;letter-spacing:-0.02em;line-height:1.3;">{{.Heading}}</h1>
<p style="margin:0 0 14px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:15px;color:#334155;line-height:24px;">{{.Lead}}</p>
<p style="margin:0 0 22px;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,'Courier New',monospace;font-size:34px;font-weight:600;color:#0f172a;letter-spacing:0.24em;line-height:1.25;">{{.Code}}</p>
{{if .Link}}<table cellpadding="0" cellspacing="0" border="0" role="presentation" style="margin:0 0 12px;">
<tr>
<td style="border-radius:10px;background-color:#0f172a;">
<a href="{{.Link}}" target="_blank" style="display:inline-block;padding:13px 24px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:15px;font-weight:600;line-height:1.2;color:#ffffff;text-decoration:none;border-radius:10px;">{{.LinkLabel}}</a>
</td>
</tr>
</table>
<p style="margin:0 0 22px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:13px;color:#64748b;line-height:20px;">{{.LinkNote}}</p>
{{end}}{{range .Notes}}<p style="margin:0 0 8px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:13px;color:#64748b;line-height:20px;">{{.}}</p>
{{end}}`

var codeEmailTmpl = template.Must(template.New("code_email_content").Parse(codeEmailContent))

// CodeSubject leads with the code, so a notification is enough to read it.
func CodeSubject(code string) string {
	return code + " is your " + config.Brand().Name + " code"
}

func (e codeEmail) render() (string, error) {
	var buf bytes.Buffer
	if err := codeEmailTmpl.Execute(&buf, e); err != nil {
		errs.CaptureException(err)
		return "", err
	}
	return renderEmailWithPreheader(e.Subject, e.Preheader, buf.String())
}

// GenerateLoginCodeHTML renders the code that confirms a password sign-in.
func GenerateLoginCodeHTML(code string, ttl time.Duration) (string, error) {
	brand := config.Brand().Name
	return codeEmail{
		Subject:   CodeSubject(code),
		Preheader: "Enter it to finish signing in.",
		Heading:   "Sign in to " + brand,
		Lead:      "Enter this code to finish signing in:",
		Code:      code,
		Notes: []string{
			"The code expires in " + humanExpiry(ttl) + " and works once. Never share it with anyone.",
			"If you were not signing in, someone else knows your password. Reset it from the sign-in page.",
		},
	}.render()
}

// GenerateRegistrationCodeHTML renders the code that confirms a new account's address.
func GenerateRegistrationCodeHTML(code string, ttl time.Duration) (string, error) {
	brand := config.Brand().Name
	return codeEmail{
		Subject:   CodeSubject(code),
		Preheader: "Enter it to finish creating your account.",
		Heading:   "Welcome to " + brand,
		Lead:      "Enter this code to finish creating your account:",
		Code:      code,
		Notes: []string{
			"The code expires in " + humanExpiry(ttl) + ". If you did not ask for it, you can ignore this email.",
		},
	}.render()
}

// GenerateEmailSignInHTML renders the code and, unless link is empty, the button.
func GenerateEmailSignInHTML(code, link string, ttl time.Duration) (string, error) {
	brand := config.Brand().Name
	return codeEmail{
		Subject:   CodeSubject(code),
		Preheader: "Enter it to sign in, or use the button inside.",
		Heading:   "Sign in to " + brand,
		Lead:      "Enter this code to sign in:",
		Code:      code,
		Link:      link,
		LinkLabel: "Sign in",
		LinkNote:  "The button works in the browser you started in. Anywhere else, use the code.",
		Notes: []string{
			"Both expire in " + humanExpiry(ttl) + " and work once. If you did not ask for this, ignore it: nobody gets in without them.",
		},
	}.render()
}
