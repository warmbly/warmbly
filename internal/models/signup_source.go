package models

import "strings"

// SignupChannel is the broad group a signup source belongs to.
type SignupChannel string

const (
	SignupChannelSearch   SignupChannel = "search"
	SignupChannelAds      SignupChannel = "ads"
	SignupChannelAI       SignupChannel = "ai"
	SignupChannelSocial   SignupChannel = "social"
	SignupChannelEmail    SignupChannel = "email"
	SignupChannelReferral SignupChannel = "referral"
	SignupChannelPartner  SignupChannel = "partner"
	SignupChannelExisting SignupChannel = "existing"
	SignupChannelUnknown  SignupChannel = "unknown"
)

// SignupEvidence is what a source was read from.
type SignupEvidence string

const (
	SignupEvidenceRecorded SignupEvidence = "recorded" // the link or referrer
	SignupEvidenceAnswer   SignupEvidence = "answer"   // the onboarding question
	SignupEvidenceNone     SignupEvidence = "none"
)

// SignupSource is where one workspace came from, under one name however it was recorded.
type SignupSource struct {
	Key      string
	Label    string
	Channel  SignupChannel
	Evidence SignupEvidence
}

// SignupOrigin is a workspace that reached us through another account.
type SignupOrigin string

const (
	SignupOriginAgencyClient     SignupOrigin = "agency_client"
	SignupOriginPlatform         SignupOrigin = "platform"
	SignupOriginPartnerLink      SignupOrigin = "partner_link"
	SignupOriginCustomerReferral SignupOrigin = "customer_referral"
)

// SignupFacts is everything known about how a workspace arrived.
type SignupFacts struct {
	UTMSource    string
	UTMMedium    string
	ReferrerHost string
	Answer       string
	Origin       SignupOrigin
	// ExistingUser marks a workspace opened by an account that was already here.
	ExistingUser bool
}

type knownSource struct {
	key     string
	label   string
	channel SignupChannel
}

var (
	srcGoogle     = knownSource{"google", "Google", SignupChannelSearch}
	srcBing       = knownSource{"bing", "Bing", SignupChannelSearch}
	srcDuckDuckGo = knownSource{"duckduckgo", "DuckDuckGo", SignupChannelSearch}
	srcYahoo      = knownSource{"yahoo", "Yahoo", SignupChannelSearch}
	srcYandex     = knownSource{"yandex", "Yandex", SignupChannelSearch}
	srcChatGPT    = knownSource{"chatgpt", "ChatGPT", SignupChannelAI}
	srcCopilot    = knownSource{"copilot", "Microsoft Copilot", SignupChannelAI}
	srcX          = knownSource{"x", "X", SignupChannelSocial}
	srcReddit     = knownSource{"reddit", "Reddit", SignupChannelSocial}
	srcFacebook   = knownSource{"facebook", "Facebook", SignupChannelSocial}
	srcInstagram  = knownSource{"instagram", "Instagram", SignupChannelSocial}
	srcLinkedIn   = knownSource{"linkedin", "LinkedIn", SignupChannelSocial}
	srcYouTube    = knownSource{"youtube", "YouTube", SignupChannelSocial}
	srcTikTok     = knownSource{"tiktok", "TikTok", SignupChannelSocial}
	srcHackerNews = knownSource{"hackernews", "Hacker News", SignupChannelSocial}
	srcWebmail    = knownSource{"webmail", "Link in an email", SignupChannelEmail}
)

// signupHosts names the sites people arrive from. A subdomain matches its parent.
var signupHosts = map[string]knownSource{
	"bing.com":              srcBing,
	"duckduckgo.com":        srcDuckDuckGo,
	"search.brave.com":      {"brave", "Brave Search", SignupChannelSearch},
	"ecosia.org":            {"ecosia", "Ecosia", SignupChannelSearch},
	"startpage.com":         {"startpage", "Startpage", SignupChannelSearch},
	"qwant.com":             {"qwant", "Qwant", SignupChannelSearch},
	"kagi.com":              {"kagi", "Kagi", SignupChannelSearch},
	"baidu.com":             {"baidu", "Baidu", SignupChannelSearch},
	"chatgpt.com":           srcChatGPT,
	"chat.openai.com":       srcChatGPT,
	"claude.ai":             {"claude", "Claude", SignupChannelAI},
	"perplexity.ai":         {"perplexity", "Perplexity", SignupChannelAI},
	"gemini.google.com":     {"gemini", "Gemini", SignupChannelAI},
	"copilot.microsoft.com": srcCopilot,
	"copilot.com":           srcCopilot,
	"grok.com":              {"grok", "Grok", SignupChannelAI},
	"deepseek.com":          {"deepseek", "DeepSeek", SignupChannelAI},
	"chat.mistral.ai":       {"mistral", "Le Chat", SignupChannelAI},
	"t.co":                  srcX,
	"x.com":                 srcX,
	"twitter.com":           srcX,
	"reddit.com":            srcReddit,
	"facebook.com":          srcFacebook,
	"instagram.com":         srcInstagram,
	"linkedin.com":          srcLinkedIn,
	"lnkd.in":               srcLinkedIn,
	"youtube.com":           srcYouTube,
	"youtu.be":              srcYouTube,
	"tiktok.com":            srcTikTok,
	"threads.net":           {"threads", "Threads", SignupChannelSocial},
	"threads.com":           {"threads", "Threads", SignupChannelSocial},
	"bsky.app":              {"bluesky", "Bluesky", SignupChannelSocial},
	"discord.com":           {"discord", "Discord", SignupChannelSocial},
	"news.ycombinator.com":  srcHackerNews,
	"github.com":            {"github", "GitHub", SignupChannelReferral},
	"producthunt.com":       {"producthunt", "Product Hunt", SignupChannelReferral},
	"mail.google.com":       srcWebmail,
	"outlook.live.com":      srcWebmail,
	"outlook.office.com":    srcWebmail,
	"mail.yahoo.com":        srcWebmail,
}

// signupTags names the utm_source values that are words rather than hosts.
var signupTags = map[string]knownSource{
	"google":      srcGoogle,
	"bing":        srcBing,
	"duckduckgo":  srcDuckDuckGo,
	"yahoo":       srcYahoo,
	"chatgpt":     srcChatGPT,
	"openai":      srcChatGPT,
	"claude":      {"claude", "Claude", SignupChannelAI},
	"perplexity":  {"perplexity", "Perplexity", SignupChannelAI},
	"gemini":      {"gemini", "Gemini", SignupChannelAI},
	"agent":       {"agent", "AI agent sign-up", SignupChannelAI},
	"x":           srcX,
	"twitter":     srcX,
	"reddit":      srcReddit,
	"facebook":    srcFacebook,
	"fb":          srcFacebook,
	"instagram":   srcInstagram,
	"ig":          srcInstagram,
	"linkedin":    srcLinkedIn,
	"youtube":     srcYouTube,
	"tiktok":      srcTikTok,
	"hackernews":  srcHackerNews,
	"hn":          srcHackerNews,
	"github":      {"github", "GitHub", SignupChannelReferral},
	"producthunt": {"producthunt", "Product Hunt", SignupChannelReferral},
	"newsletter":  {"newsletter", "Newsletter", SignupChannelEmail},
}

// signupAnswers names what the onboarding question accepts. "other" names nothing.
var signupAnswers = map[string]knownSource{
	"google":   srcGoogle,
	"chatgpt":  srcChatGPT,
	"ai":       {"other_ai", "Another AI assistant", SignupChannelAI},
	"linkedin": srcLinkedIn,
	"youtube":  srcYouTube,
	"x":        srcX,
	"reddit":   srcReddit,
	"facebook": srcFacebook,
	"github":   {"github", "GitHub", SignupChannelReferral},
	"article":  {"article", "Blog or article", SignupChannelReferral},
	"friend":   {"friend", "Friend or colleague", SignupChannelPartner},
	"other":    {},
}

// ValidSignupAnswer reports whether the onboarding question offers this answer.
func ValidSignupAnswer(answer string) bool {
	_, ok := signupAnswers[answer]
	return ok
}

// signInHosts redirect people back from a sign-in or checkout; they sent nobody.
var signInHosts = []string{
	"accounts.google.com", "login.microsoftonline.com", "login.live.com",
	"appleid.apple.com", "checkout.stripe.com",
}

func hostWithin(host, parent string) bool {
	return host == parent || strings.HasSuffix(host, "."+parent)
}

// sourceForHost names a host, longest known parent first.
func sourceForHost(host string) (knownSource, bool) {
	host = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(host)), "www.")
	if !strings.Contains(host, ".") {
		return knownSource{}, false
	}
	for _, signIn := range signInHosts {
		if hostWithin(host, signIn) {
			return knownSource{}, false
		}
	}
	for h := host; strings.Contains(h, "."); h = h[strings.Index(h, ".")+1:] {
		if s, ok := signupHosts[h]; ok {
			return s, true
		}
	}
	// Search engines with a domain per country: google.de, search.yahoo.co.jp, yandex.kz.
	for _, engine := range []knownSource{srcGoogle, srcYahoo, srcYandex} {
		if strings.HasPrefix(host, engine.key+".") || strings.Contains(host, "."+engine.key+".") {
			return engine, true
		}
	}
	return knownSource{host, host, SignupChannelReferral}, true
}

var paidMediums = map[string]bool{
	"cpc": true, "ppc": true, "cpm": true, "cpv": true, "paid": true, "paidsearch": true, "paid_search": true,
	"paid-search": true, "paidsocial": true, "paid_social": true, "paid-social": true, "display": true, "ads": true, "ad": true,
}

// sourceForTag names a tagged link by its utm_source and utm_medium.
func sourceForTag(source, medium string) (knownSource, bool) {
	source = strings.ToLower(strings.TrimSpace(source))
	medium = strings.ToLower(strings.TrimSpace(medium))
	if source == "" && medium == "" {
		return knownSource{}, false
	}
	s, known := signupTags[source]
	switch {
	case known:
	case source == "":
		s = knownSource{"medium:" + medium, "Tagged " + medium, SignupChannelReferral}
	case strings.Contains(source, ".") && !strings.Contains(source, ":"):
		s, known = sourceForHost(source)
		if !known {
			s = knownSource{source, source, SignupChannelReferral}
		}
	default:
		// Namespaced: a link can carry any word, including one of our own keys.
		s = knownSource{"tag:" + source, source, SignupChannelReferral}
	}
	switch {
	case paidMediums[medium]:
		return knownSource{"ads:" + s.key, s.label + " Ads", SignupChannelAds}, true
	case medium == "email" || medium == "newsletter":
		return knownSource{"email:" + s.key, s.label + " email", SignupChannelEmail}, true
	case !known && strings.Contains(medium, "social"):
		s.channel = SignupChannelSocial
	}
	return s, true
}

// Source resolves the facts to one source: another account first, then what the
// link and referrer recorded, then what the person answered at onboarding.
func (f SignupFacts) Source() SignupSource {
	recorded := func(s knownSource) SignupSource {
		return SignupSource{Key: s.key, Label: s.label, Channel: s.channel, Evidence: SignupEvidenceRecorded}
	}
	switch f.Origin {
	case SignupOriginAgencyClient:
		return recorded(knownSource{string(f.Origin), "Agency client workspace", SignupChannelPartner})
	case SignupOriginPlatform:
		return recorded(knownSource{string(f.Origin), "Partner platform", SignupChannelPartner})
	case SignupOriginPartnerLink:
		return recorded(knownSource{string(f.Origin), "Partner link", SignupChannelPartner})
	case SignupOriginCustomerReferral:
		return recorded(knownSource{string(f.Origin), "Customer referral", SignupChannelPartner})
	}
	if s, ok := sourceForTag(f.UTMSource, f.UTMMedium); ok {
		return recorded(s)
	}
	if s, ok := sourceForHost(f.ReferrerHost); ok {
		return recorded(s)
	}
	if f.ExistingUser {
		return recorded(knownSource{"existing_user", "Another workspace by an existing user", SignupChannelExisting})
	}
	if s := signupAnswers[f.Answer]; s.key != "" {
		return SignupSource{Key: s.key, Label: s.label, Channel: s.channel, Evidence: SignupEvidenceAnswer}
	}
	return SignupSource{Key: "unknown", Label: "Direct or unknown", Channel: SignupChannelUnknown, Evidence: SignupEvidenceNone}
}
