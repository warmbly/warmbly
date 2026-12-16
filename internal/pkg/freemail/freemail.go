// Package freemail names the consumer mailbox providers, whose domains never identify a company.
package freemail

import "strings"

var domains = map[string]bool{
	"gmail.com": true, "googlemail.com": true,
	"outlook.com": true, "hotmail.com": true, "live.com": true, "msn.com": true,
	"hotmail.co.uk": true, "outlook.de": true, "hotmail.fr": true, "live.co.uk": true,
	"yahoo.com": true, "yahoo.co.uk": true, "yahoo.fr": true, "yahoo.de": true, "ymail.com": true, "rocketmail.com": true,
	"icloud.com": true, "me.com": true, "mac.com": true,
	"aol.com": true, "proton.me": true, "protonmail.com": true, "pm.me": true,
	"gmx.com": true, "gmx.de": true, "gmx.net": true, "web.de": true, "t-online.de": true,
	"mail.com": true, "yandex.com": true, "yandex.ru": true, "mail.ru": true,
	"zoho.com": true, "zohomail.com": true, "fastmail.com": true, "hey.com": true, "tutanota.com": true,
	"qq.com": true, "163.com": true, "126.com": true, "naver.com": true,
	"comcast.net": true, "verizon.net": true, "att.net": true, "sbcglobal.net": true,
	"hotmail.de": true, "live.de": true, "freenet.de": true, "posteo.de": true, "mailbox.org": true,
	"orange.fr": true, "free.fr": true, "laposte.net": true, "libero.it": true, "seznam.cz": true,
}

// IsDomain reports whether domain belongs to a consumer mailbox provider.
func IsDomain(domain string) bool {
	return domains[strings.ToLower(strings.TrimSpace(domain))]
}

// CompanyDomain is the address's domain, or "" when it is a consumer provider's or there is none.
func CompanyDomain(email string) string {
	at := strings.LastIndex(email, "@")
	if at < 0 {
		return ""
	}
	d := strings.ToLower(strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(email[at+1:]), ">")))
	if d == "" || domains[d] {
		return ""
	}
	return d
}
