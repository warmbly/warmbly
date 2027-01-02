package generation

import (
	"net/netip"
	"net/url"
	"strings"
)

// serviceNames is what a person is told when an outside service receives what
// an AI feature works on. Services an operator runs themselves have no entry.
var serviceNames = map[string]string{
	"openai":     "OpenAI",
	"openrouter": "OpenRouter",
	"groq":       "Groq",
	"anthropic":  "Anthropic",
	"brave":      "Brave Search",
	"ddgs":       "DuckDuckGo",
	"firecrawl":  "Firecrawl",
	"jina":       "Jina AI",
	"keenable":   "Keenable",
	"searchapi":  "SearchApi",
	"serper":     "Serper",
	"tavily":     "Tavily",
	"tinyfish":   "TinyFish",
	"upapi":      "UpAPI",
}

// ModelServiceName names the outside service the configured provider sends
// content to, or "" for a model the operator runs.
func ModelServiceName(s ProviderSettings) string {
	name := strings.ToLower(strings.TrimSpace(s.Provider))
	if name == "" {
		name = "openai"
	}
	base := strings.TrimSpace(s.BaseURL)
	if base == "" || name == "anthropic" {
		return serviceNames[name]
	}
	host := publicHost(base)
	for id, domain := range map[string]string{"openai": "openai.com", "openrouter": "openrouter.ai", "groq": "groq.com", "anthropic": "anthropic.com"} {
		if host == domain || strings.HasSuffix(host, "."+domain) {
			return serviceNames[id]
		}
	}
	return host
}

// WebServiceNames names the outside search and page-reading services in the
// given comma-separated provider lists, in order and once each.
func WebServiceNames(lists ...string) []string {
	out := []string{}
	seen := map[string]bool{}
	for _, id := range strings.Split(strings.Join(lists, ","), ",") {
		name := serviceNames[strings.ToLower(strings.TrimSpace(id))]
		if name != "" && !seen[name] {
			seen[name] = true
			out = append(out, name)
		}
	}
	return out
}

// publicHost is the host of a URL on the public internet, or "".
func publicHost(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	if _, err := netip.ParseAddr(host); err == nil || !strings.Contains(host, ".") {
		return ""
	}
	for _, suffix := range []string{".local", ".internal", ".lan", ".localhost", ".home.arpa"} {
		if strings.HasSuffix(host, suffix) {
			return ""
		}
	}
	return host
}
