package generation

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestEachSearchProviderReadsItsAnswer(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/ddgs/search/text":
			if r.URL.Query().Get("query") != "acme boise" || r.URL.Query().Get("max_results") != "3" {
				http.Error(w, "query", http.StatusBadRequest)
				return
			}
			_, _ = w.Write([]byte(`{"results":[{"title":"Acme","href":"https://acme.com/","body":"Plumbing"}]}`))
		case "/jina/":
			if r.URL.Query().Get("q") != "acme boise" || r.Header.Get("Authorization") != "Bearer k" {
				http.Error(w, "auth", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"code":200,"data":[{"title":"Acme","url":"https://acme.com/","description":"Plumbing"}]}`))
		case "/brave":
			if r.Header.Get("X-Subscription-Token") != "k" || r.URL.Query().Get("count") != "3" {
				http.Error(w, "auth", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"web":{"results":[{"title":"Acme","url":"https://acme.com/","description":"Plumbing"}]}}`))
		case "/tavily":
			body, _ := io.ReadAll(r.Body)
			var in map[string]any
			_ = json.Unmarshal(body, &in)
			if r.Header.Get("Authorization") != "Bearer k" || in["query"] != "acme boise" {
				http.Error(w, "auth", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"results":[{"title":"Acme","url":"https://acme.com/","content":"Plumbing"}]}`))
		case "/firecrawl/v2/search":
			body, _ := io.ReadAll(r.Body)
			var in map[string]any
			_ = json.Unmarshal(body, &in)
			if r.Header.Get("Authorization") != "Bearer k" || in["query"] != "acme boise" || in["origin"] != "warmbly" || in["limit"] != float64(3) {
				http.Error(w, "auth", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"success":true,"data":{"web":[{"title":"Acme","url":"https://acme.com/","description":"Plumbing"}]}}`))
		case "/tinyfish/":
			if r.Method != http.MethodGet || r.Header.Get("X-API-Key") != "k" || r.Header.Get("X-TF-Client-Name") != "warmbly" || r.URL.Query().Get("query") != "acme boise" || len(r.URL.Query()) != 1 {
				http.Error(w, "auth", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"query":"acme boise","results":[{"position":1,"site_name":"acme.com","title":"Acme","snippet":"Plumbing","url":"https://acme.com/"}],"total_results":1,"page":0}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	for _, b := range []SearchBackend{
		{Provider: "ddgs", URL: srv.URL + "/ddgs"},
		{Provider: "jina", URL: srv.URL + "/jina", Key: "k"},
		{Provider: "brave", URL: srv.URL + "/brave", Key: "k"},
		{Provider: "tavily", URL: srv.URL + "/tavily", Key: "k"},
		{Provider: "firecrawl", URL: srv.URL + "/firecrawl", Key: "k"},
		{Provider: "tinyfish", URL: srv.URL + "/tinyfish", Key: "k"},
	} {
		c := NewSearchClient(b.Provider, b.URL, b.Key)
		if c == nil {
			t.Fatalf("%s: not built", b.Provider)
		}
		res, err := c.Search(context.Background(), "acme boise", 3)
		if err != nil {
			t.Fatalf("%s: %v", b.Provider, err)
		}
		if len(res) != 1 || res[0] != (SearchResult{Title: "Acme", URL: "https://acme.com/", Snippet: "Plumbing"}) {
			t.Fatalf("%s: %+v", b.Provider, res)
		}
	}
}

func TestSearchFallsBackDownTheList(t *testing.T) {
	down := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, "ratelimited", http.StatusTooManyRequests)
	}))
	defer down.Close()
	empty := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"results":[]}`))
	}))
	defer empty.Close()
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"results":[{"title":"Acme","url":"https://acme.com/","content":"x"}]}`))
	}))
	defer up.Close()
	env := map[string]string{
		"SEARCH_PROVIDER":       "ddgs, searxng,jina",
		"SEARCH_API_URL":        down.URL,
		"SEARCH_SEARXNG_URL":    empty.URL,
		"SEARCH_JINA_API_KEY":   "",
		"SEARCH_TAVILY_API_KEY": "unused",
	}
	// jina has no key, so the chain is ddgs then searxng; neither answers.
	c := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] })
	if _, err := c.Search(context.Background(), "acme", 3); err == nil || !strings.Contains(err.Error(), "429") {
		t.Fatalf("err = %v", err)
	}
	env["SEARCH_PROVIDER"] = "ddgs,searxng"
	env["SEARCH_SEARXNG_URL"] = up.URL
	res, err := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] }).Search(context.Background(), "acme", 3)
	if err != nil || len(res) != 1 {
		t.Fatalf("res %v, err %v", res, err)
	}
}

func TestSingleProviderSettingsStillWork(t *testing.T) {
	env := map[string]string{"SEARCH_PROVIDER": "serper", "SEARCH_API_KEY": "k"}
	if c, ok := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] }).(*serperClient); !ok || c.apiKey != "k" {
		t.Fatalf("serper from the old settings: %#v", c)
	}
}

func TestFirecrawlSearchConfigAndErrors(t *testing.T) {
	if c := NewSearchClient("firecrawl", "", ""); c != nil {
		t.Fatalf("expected nil client without api key, got %#v", c)
	}

	env := map[string]string{
		"SEARCH_PROVIDER":          "firecrawl",
		"SEARCH_FIRECRAWL_API_KEY": "fc-test-key",
	}
	c, ok := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] }).(*firecrawlClient)
	if !ok || c.apiKey != "fc-test-key" || c.endpoint != "https://api.firecrawl.dev/v2/search" {
		t.Fatalf("unexpected firecrawl client from config: %#v", c)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/err/v2/search":
			_, _ = w.Write([]byte(`{"success":false,"error":"Invalid API key"}`))
		case "/md/v2/search":
			_, _ = w.Write([]byte(`{"success":true,"data":{"web":[{"title":"Doc","url":"https://acme.com/doc","markdown":"Line one\n\nLine two"},{"title":"Skip","url":""}]}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	errClient := NewSearchClient("firecrawl", srv.URL+"/err", "fc-bad")
	if _, err := errClient.Search(context.Background(), "acme", 3); err == nil || !strings.Contains(err.Error(), "Invalid API key") {
		t.Fatalf("expected api error, got %v", err)
	}

	mdClient := NewSearchClient("firecrawl", srv.URL+"/md/v2/search", "")
	res, err := mdClient.Search(context.Background(), "acme", 3)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(res) != 1 || res[0] != (SearchResult{Title: "Doc", URL: "https://acme.com/doc", Snippet: "Line one Line two"}) {
		t.Fatalf("unexpected results: %+v", res)
	}
}

func TestTinySearchConfigAndPage(t *testing.T) {
	if c := NewSearchClient("tinyfish", "", ""); c != nil {
		t.Fatalf("expected nil client without api key, got %#v", c)
	}

	env := map[string]string{
		"SEARCH_PROVIDER":         "tinyfish",
		"SEARCH_TINYFISH_API_KEY": "tf-test-key",
	}
	c, ok := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] }).(*tinyfishClient)
	if !ok || c.apiKey != "tf-test-key" || c.endpoint != "https://api.search.tinyfish.ai" {
		t.Fatalf("unexpected tinyfish client from config: %#v", c)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/denied/":
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":{"code":"INVALID_API_KEY","message":"Invalid or expired API key"}}`))
		case "/page/":
			_, _ = w.Write([]byte(`{"results":[{"title":"Skip","url":""},{"title":"A","url":"https://a.com/","snippet":"a"},{"title":"B","url":"https://b.com/","snippet":"b"},{"title":"C","url":"https://c.com/","snippet":"c"}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	if _, err := NewSearchClient("tinyfish", srv.URL+"/denied", "tf-bad").Search(context.Background(), "acme", 3); err == nil || !strings.Contains(err.Error(), "401") || strings.Contains(err.Error(), "tf-bad") {
		t.Fatalf("expected a 401 error without the key, got %v", err)
	}
	res, err := NewSearchClient("tinyfish", srv.URL+"/page", "k").Search(context.Background(), "acme", 2)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(res) != 2 || res[0].URL != "https://a.com/" || res[1].URL != "https://b.com/" {
		t.Fatalf("expected the first two results with a URL, got %+v", res)
	}
}
