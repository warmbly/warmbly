package templates

import (
	"bytes"
	"html/template"
	"strings"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

// ─── Centralized Business Details ────────────────────────────────
// Branding and legal info for every email template, resolved from
// config.Brand() so the footer, the sign-in screen and a public form page all
// say the same thing about who this deployment is.
//
// These are functions, not constants, because a self-hosted install must not
// send mail attributed to Mindroot Ltd with links to someone else's dashboard.
// On a self-host the hosted defaults are not a fallback at all: they are
// another company's registered details and another company's website. Unset
// means unset there, and the footer drops the row rather than filling it with
// ours.

// CompanyName is the product name in subjects and the header. Unlike the legal
// details it is true of a self-host too: it is the software's name.
func CompanyName() string { return config.Brand().Name }

// AppURL is the dashboard base every emailed link is built from.
func AppURL() string { return config.AppBaseURL() }

// footerLink is one entry in the footer's link row. It is a list rather than
// three fixed slots so an install that configured none of them renders no row
// instead of three links to nowhere.
type footerLink struct {
	Label string
	URL   string
}

type baseData struct {
	Subject        string
	Preheader      string
	MarkURL        string
	Content        template.HTML
	CompanyName    string
	FooterLinks    []footerLink
	LegalLine      string
	RegisteredAddr string
}

// footerLinks is the configured subset of privacy, terms and website.
func footerLinks(b config.BrandConfig) []footerLink {
	var links []footerLink
	for _, l := range []footerLink{
		{Label: "Privacy", URL: b.PrivacyURL},
		{Label: "Terms", URL: b.TermsURL},
		{Label: b.WebsiteLabel(), URL: b.WebsiteURL},
	} {
		if l.URL != "" && l.Label != "" {
			links = append(links, l)
		}
	}
	return links
}

// legalLine is the Companies Act 2006 identification line, which only the
// hosted service is the subject of. A self-host renders no line rather than
// naming a company that has nothing to do with the mail it just sent.
func legalLine(b config.BrandConfig) string {
	parts := []string{}
	for _, p := range []string{b.LegalEntity, b.CompanyNumber, b.PlaceOfReg} {
		if p = strings.TrimSpace(p); p != "" {
			parts = append(parts, p)
		}
	}
	if len(parts) == 0 {
		return ""
	}
	return "\u00a9 " + strings.Join(parts, " \u00b7 ")
}

// markURL is the icon the dashboard itself serves. Gmail drops inline SVG, so an
// instance a recipient can reach over https shows a hosted image instead.
func markURL() string {
	if app := AppURL(); strings.HasPrefix(app, "https://") {
		return app + "/web-app-manifest-192x192.png"
	}
	return ""
}

var baseTmpl = template.Must(template.New("base").Parse(baseHTML))

func renderEmail(subject, content string) (string, error) {
	return renderEmailWithPreheader(subject, "", content)
}

// renderEmailWithPreheader also sets the line an inbox shows after the subject.
func renderEmailWithPreheader(subject, preheader, content string) (string, error) {
	// One read of the environment per render, so the header, the links and
	// the legal line can never disagree with each other.
	brand := config.Brand()
	data := baseData{
		Subject:        subject,
		Preheader:      preheader,
		MarkURL:        markURL(),
		Content:        template.HTML(content),
		CompanyName:    brand.Name,
		FooterLinks:    footerLinks(brand),
		LegalLine:      legalLine(brand),
		RegisteredAddr: brand.Address,
	}
	var buf bytes.Buffer
	if err := baseTmpl.Execute(&buf, data); err != nil {
		errs.CaptureException(err)
		return "", err
	}
	return buf.String(), nil
}

// Transactional email shell: one white card under a sky rule, holding the
// brand, the message and the footer. Tables and inline styles only, because
// that is what mail clients render.
const baseHTML = `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1.0"/>
<meta name="color-scheme" content="light only"/>
<meta name="supported-color-schemes" content="light"/>
<title>{{.Subject}}</title>
</head>
<body style="margin:0;padding:0;background-color:#f5f6f8;-webkit-text-size-adjust:100%;-ms-text-size-adjust:100%;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;color:#0f172a;">
{{if .Preheader}}<span style="display:none!important;visibility:hidden;opacity:0;height:0;width:0;overflow:hidden;mso-hide:all;">{{.Preheader}}</span>
{{end}}<table width="100%" cellpadding="0" cellspacing="0" border="0" role="presentation" style="background-color:#f5f6f8;">
<tr>
<td align="center" style="padding:40px 16px;">
<table cellpadding="0" cellspacing="0" border="0" width="100%" align="center" role="presentation" style="max-width:520px;width:100%;background-color:#ffffff;border:1px solid #e2e8f0;border-top:3px solid #38bdf8;border-radius:12px;">
<tr>
<td style="padding:28px 32px 0;">
<table cellpadding="0" cellspacing="0" border="0" role="presentation">
<tr>
<td valign="middle" style="padding-right:10px;line-height:0;">
{{if .MarkURL}}<img src="{{.MarkURL}}" width="28" height="28" alt="" style="display:block;width:28px;height:28px;border:0;border-radius:7px;"/>{{else}}<svg width="22" height="22" viewBox="0 0 746 764" fill="none" xmlns="http://www.w3.org/2000/svg" style="display:block;">
<path d="M222.805 644.772L186.274 108.881L704.5 451.158L484.5 451.158L245.5 196.158L444 463.5L222.805 644.772Z" fill="#0f172a"/>
</svg>{{end}}
</td>
<td valign="middle">
<span style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-weight:700;font-size:16px;line-height:1.2;color:#0f172a;letter-spacing:-0.02em;">{{.CompanyName}}</span>
</td>
</tr>
</table>
</td>
</tr>
<tr>
<td style="padding:26px 32px 28px;">
{{.Content}}
</td>
</tr>
{{if or .FooterLinks .LegalLine .RegisteredAddr}}<tr>
<td style="padding:18px 32px 26px;border-top:1px solid #eef2f6;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:12px;line-height:19px;color:#94a3b8;">
{{if .FooterLinks}}<p style="margin:0 0 6px;">{{range $i, $link := .FooterLinks}}{{if $i}}<span style="color:#cbd5e1;">&nbsp;·&nbsp;</span>
{{end}}<a href="{{$link.URL}}" style="color:#64748b;text-decoration:none;">{{$link.Label}}</a>
{{end}}</p>{{end}}
{{if .LegalLine}}<p style="margin:0;">{{.LegalLine}}</p>{{end}}
{{if .RegisteredAddr}}<p style="margin:0;">{{.RegisteredAddr}}</p>{{end}}
</td>
</tr>{{end}}
</table>
</td>
</tr>
</table>
</body>
</html>`
