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

// WebServiceNames names the outside search and page-reading services the
// instance is configured with, in order and once each. A provider with no name
// of its own is named by its endpoint's public host.
func WebServiceNames(get SearchLookup) []string {
	out := []string{}
	seen := map[string]bool{}
	for _, kind := range []struct{ list, listKey, prefix, prefixKey string }{
		{"SEARCH_PROVIDER", "search/provider", "SEARCH_", "search/"},
		{"WEB_READER", "web_reader/providers", "WEB_READER_", "web_reader/"},
	} {
		first := true
		for _, id := range strings.Split(get(kind.list, kind.listKey, false), ",") {
			id = strings.ToLower(strings.TrimSpace(id))
			if id == "" {
				continue
			}
			primary := first
			first = false
			name := serviceNames[id]
			if name == "" {
				endpoint := get(kind.prefix+strings.ToUpper(id)+"_URL", kind.prefixKey+id+"_url", false)
				if endpoint == "" && primary && kind.prefix == "SEARCH_" {
					endpoint = get("SEARCH_API_URL", "search/api_url", false)
				}
				name = publicHost(endpoint)
			}
			if name != "" && !seen[name] {
				seen[name] = true
				out = append(out, name)
			}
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
