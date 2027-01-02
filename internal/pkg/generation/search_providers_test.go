package generation

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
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
		case "/searchapi":
			if r.URL.Query().Get("engine") != "google" || r.URL.Query().Get("q") != "acme boise" || r.Header.Get("Authorization") != "Bearer k" {
				http.Error(w, "auth", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"search_metadata":{},"organic_results":[{"title":"Acme","link":"https://acme.com/","domain":"acme.com","snippet":"Plumbing"}]}`))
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
		{Provider: "searchapi", URL: srv.URL + "/searchapi", Key: "k"},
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

func TestSearchApiConfig(t *testing.T) {
	if c := NewSearchClient("searchapi", "", ""); c != nil {
		t.Fatalf("expected nil client without api key, got %#v", c)
	}
	env := map[string]string{"SEARCH_PROVIDER": "searchapi", "SEARCH_SEARCHAPI_API_KEY": "k"}
	c, ok := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] }).(*searchapiClient)
	if !ok || c.apiKey != "k" || c.endpoint != "https://www.searchapi.io/api/v1/search" {
		t.Fatalf("unexpected searchapi client from config: %#v", c)
	}
}

func TestSearchApiNamesTheSiteBehindARedirect(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"search_metadata":{},"organic_results":[
			{"title":"Acme","link":"https://www.google.com/goto?url=a","link_token":"t1","domain":"www.acme.com","snippet":"Plumbing"},
			{"title":"No token","link":"https://www.google.com/goto?url=b","domain":"b.example"},
			{"title":"No site","link":"https://www.google.com/goto?url=c","link_token":"t3"},
			{"title":"No link","domain":"d.example"},
			{"title":"Script","link":"javascript:alert(1)","domain":"e.example"},
			{"title":"Direct","link":"https://f.example/goto?url=x","domain":"f.example"},
			{"title":"Over the limit","link":"https://g.example/","domain":"g.example"}]}`))
	}))
	defer srv.Close()
	res, err := NewSearchClient("searchapi", srv.URL, "k").Search(context.Background(), "acme", 4)
	if err != nil {
		t.Fatal(err)
	}
	want := []SearchResult{
		{Title: "Acme (www.acme.com)", URL: "https://www.google.com/goto?url=a", Snippet: "Plumbing", Host: "www.acme.com"},
		{Title: "No token (b.example)", URL: "https://www.google.com/goto?url=b", Host: "b.example"},
		{Title: "No site", URL: "https://www.google.com/goto?url=c"},
		{Title: "Direct", URL: "https://f.example/goto?url=x"},
	}
	if !slices.Equal(res, want) {
		t.Fatalf("got %+v, want %+v", res, want)
	}
}

func TestSearchApiKeepsTheQueryOfAConfiguredEndpoint(t *testing.T) {
	var got url.Values
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = r.URL.Query()
		_, _ = w.Write([]byte(`{"search_metadata":{}}`))
	}))
	defer srv.Close()
	for suffix, want := range map[string]url.Values{
		"":                           {"engine": {"google"}, "q": {"acme & co"}},
		"/search?engine=google":      {"engine": {"google"}, "q": {"acme & co"}},
		"/search?gl=de&engine=other": {"gl": {"de"}, "engine": {"google"}, "q": {"acme & co"}},
	} {
		got = nil
		if _, err := NewSearchClient("searchapi", srv.URL+suffix, "k").Search(context.Background(), "acme & co", 3); err != nil {
			t.Fatal(err)
		}
		if !maps.EqualFunc(got, want, slices.Equal) {
			t.Fatalf("endpoint %q sent %v, want %v", suffix, got, want)
		}
	}
}

func TestSearchApiTellsNoResultsFromFailures(t *testing.T) {
	for name, tc := range map[string]struct {
		status int
		body   string
		err    string
	}{
		"nothing found":       {200, `{"search_metadata":{},"error":"Google didn't return any results."}`, ""},
		"no organic results":  {200, `{"search_metadata":{}}`, ""},
		"another error":       {200, `{"search_metadata":{},"error":"SECRET-PAYLOAD"}`, "answered with an error"},
		"not a search answer": {200, `{}`, "without results or search metadata"},
		"nothing usable":      {200, `{"search_metadata":{},"organic_results":[{"title":"SECRET-PAYLOAD"}]}`, "no usable result"},
		"rejected key":        {401, `{"error":"SECRET-PAYLOAD"}`, "status 401"},
		"not JSON":            {200, `<html>SECRET-PAYLOAD</html>`, "decode searchapi response"},
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer srv.Close()
			res, err := NewSearchClient("searchapi", srv.URL, "test-key").Search(context.Background(), "acme", 3)
			if len(res) != 0 {
				t.Fatalf("results = %+v", res)
			}
			if tc.err == "" {
				if err != nil {
					t.Fatalf("err = %v", err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tc.err) {
				t.Fatalf("err = %v, want %q", err, tc.err)
			}
			if strings.Contains(err.Error(), "SECRET-PAYLOAD") || strings.Contains(err.Error(), "test-key") {
				t.Fatalf("the error leaks the answer or the key: %v", err)
			}
		})
	}
}

func TestSerpApiSearchFromConfig(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		want := url.Values{"engine": {"google_light"}, "q": {"acme & co"}, "api_key": {"test-key"}, "tenant": {"acme/"}}
		if r.Method != http.MethodGet || r.URL.Path != "/search.json" || !maps.EqualFunc(r.URL.Query(), want, slices.Equal) {
			http.Error(w, "unexpected search request", http.StatusBadRequest)
			return
		}
		_, _ = w.Write([]byte(`{"organic_results":[
			{"title":"Acme","link":"https://acme.example/","snippet":"Plumbing","position":1},
			{"title":"Unusable","link":"https://:443/","position":2},
			{"title":"Other","link":"https://other.example/","position":3},
			{"title":"Over the limit","link":"https://more.example/","position":4}]}`))
	}))
	defer srv.Close()
	env := map[string]string{
		"SEARCH_PROVIDER":        "serpapi",
		"SEARCH_SERPAPI_API_KEY": "test-key",
		"SEARCH_SERPAPI_URL":     srv.URL + "/search.json?engine=other&tenant=acme/",
	}
	c := SearchFromConfig(func(k, _ string, _ bool) string { return env[k] })
	if c == nil {
		t.Fatal("SerpApi not configured")
	}
	got, err := trustSerpApiTestServer(c, srv).Search(context.Background(), "acme & co", 2)
	if err != nil {
		t.Fatal(err)
	}
	want := []SearchResult{
		{Title: "Acme", URL: "https://acme.example/", Snippet: "Plumbing"},
		{Title: "Other", URL: "https://other.example/"},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestSerpApiTellsNoResultsFromFailures(t *testing.T) {
	const key = "test-key"
	for name, tc := range map[string]struct {
		status int
		body   string
		err    string
	}{
		"nothing found":       {200, `{"error":"Google Light hasn't returned any results for this query."}`, ""},
		"Google no results":   {200, `{"error":"Google hasn't returned any results for this query."}`, ""},
		"no organic results":  {200, `{"search_metadata":{},"organic_results":[]}`, ""},
		"not a search answer": {200, `{}`, "without results or search metadata"},
		"another error":       {200, `{"error":"` + key + `"}`, "answered with an error"},
		"rejected key":        {401, `{"error":"` + key + `"}`, "status 401"},
		"account denied":      {403, `{"error":"` + key + `"}`, "status 403"},
		"rate limited":        {429, `{"error":"` + key + `"}`, "status 429"},
		"not JSON":            {200, `<html>` + key + `</html>`, "decode SerpApi response"},
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer srv.Close()
			c := trustSerpApiTestServer(NewSearchClient("serpapi", srv.URL, key), srv)
			res, err := c.Search(context.Background(), "acme", 3)
			if len(res) != 0 {
				t.Fatalf("results = %+v", res)
			}
			if tc.err == "" {
				if err != nil {
					t.Fatal(err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tc.err) {
				t.Fatalf("err = %v, want %q", err, tc.err)
			}
			if strings.Contains(err.Error(), key) {
				t.Fatal("error includes the key")
			}
		})
	}
}

func TestSerpApiRefusesRedirects(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/search.json" {
			http.Redirect(w, r, "/redirected?"+r.URL.RawQuery, http.StatusFound)
			return
		}
		t.Error("SerpApi followed a same-host redirect")
		_, _ = w.Write([]byte(`{"organic_results":[{"title":"Acme","link":"https://acme.example/"}]}`))
	}))
	defer srv.Close()
	c := trustSerpApiTestServer(NewSearchClient("serpapi", srv.URL+"/search.json", "test-key"), srv)
	_, err := c.Search(context.Background(), "acme", 3)
	if err == nil || !strings.Contains(err.Error(), "status 302") {
		t.Fatalf("err = %v, want status 302", err)
	}
}

func TestSerpApiRedactsTransportErrors(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		// net/http reports a bad Location with the original request URL.
		w.Header().Set("Location", "%zz")
		w.WriteHeader(http.StatusFound)
	}))
	defer srv.Close()
	c := trustSerpApiTestServer(NewSearchClient("serpapi", srv.URL, "test-key"), srv)
	_, err := c.Search(context.Background(), "acme", 3)
	if err == nil {
		t.Fatal("expected request failure")
	}
	if strings.Contains(err.Error(), "test-key") || strings.Contains(err.Error(), srv.URL) {
		t.Fatal("transport error includes the request URL or key")
	}
}

func TestSerpApiKeepsCancellationWhileReading(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"organic_results":[`))
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}))
	defer srv.Close()
	c := trustSerpApiTestServer(NewSearchClient("serpapi", srv.URL, "test-key"), srv)
	hc := c.(*serpapiClient).http
	hc.Transport = cancelAfterHeaders{hc.Transport, cancel}
	if _, err := c.Search(ctx, "acme", 3); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
}

type cancelAfterHeaders struct {
	http.RoundTripper
	cancel context.CancelFunc
}

func (t cancelAfterHeaders) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := t.RoundTripper.RoundTrip(r)
	t.cancel()
	return resp, err
}

func TestSerpApiRefusesPlaintextEndpoints(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("SerpApi sent a plaintext request")
	}))
	defer srv.Close()
	_, err := NewSearchClient("serpapi", srv.URL, "test-key").Search(context.Background(), "acme", 3)
	if err == nil || !strings.Contains(err.Error(), "must be an HTTPS URL") {
		t.Fatalf("err = %v, want HTTPS requirement", err)
	}
}

func trustSerpApiTestServer(c SearchClient, srv *httptest.Server) SearchClient {
	c.(*serpapiClient).http.Transport = srv.Client().Transport
	return c
}

func TestSearchApiRejectsAKeyAHeaderCannotCarry(t *testing.T) {
	called := false
	srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { called = true }))
	defer srv.Close()
	for _, key := range []string{"bad\nkey", "bad key", "badkéy"} {
		_, err := NewSearchClient("searchapi", srv.URL, key).Search(context.Background(), "acme", 3)
		if err == nil || !strings.Contains(err.Error(), "API key contains") || strings.Contains(err.Error(), key) {
			t.Fatalf("err = %v", err)
		}
	}
	if called {
		t.Fatal("a request was sent with a bad key")
	}
}
