package twentyrest

import (
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestParseOrigin(t *testing.T) {
	tests := []struct {
		name string
		raw  string
		want string
		ok   bool
	}{
		{name: "https origin", raw: "https://crm.example", want: "https://crm.example", ok: true},
		{name: "trailing slash", raw: "https://crm.example/", want: "https://crm.example", ok: true},
		{name: "8443", raw: "https://crm.example:8443", want: "https://crm.example:8443", ok: true},
		{name: "http refused", raw: "http://crm.example", ok: false},
		{name: "path refused", raw: "https://crm.example/rest", ok: false},
		{name: "query refused", raw: "https://crm.example?x=1", ok: false},
		{name: "fragment refused", raw: "https://crm.example/#x", ok: false},
		{name: "userinfo refused", raw: "https://user:pass@crm.example", ok: false},
		{name: "non web port refused", raw: "https://crm.example:5432", ok: false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := ParseOrigin(tt.raw)
			if (err == nil) != tt.ok {
				t.Fatalf("ParseOrigin(%q) error=%v, want ok=%v", tt.raw, err, tt.ok)
			}
			if tt.ok && got.String() != tt.want {
				t.Fatalf("origin=%q, want %q", got.String(), tt.want)
			}
		})
	}
}

func TestRouteURL(t *testing.T) {
	origin, err := ParseOrigin("https://crm.example/")
	if err != nil {
		t.Fatal(err)
	}
	got, err := routeURL(origin, "/people", url.Values{"limit": {"1"}, "filter": {`email[eq]:"a@example.com"`}})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(got, "https://crm.example/people?") || !strings.Contains(got, "limit=1") {
		t.Fatalf("route=%q", got)
	}
	for _, route := range []string{"people", "//evil.example/path", "https://evil.example/path", "/people#fragment"} {
		if _, err := routeURL(origin, route, nil); err == nil {
			t.Fatalf("route %q was accepted", route)
		}
	}
}

func TestErrorDoesNotExposeSensitiveData(t *testing.T) {
	err := (&Error{Status: 401, Category: CategoryUnauthorized, RetryAfter: 3 * time.Second}).Error()
	for _, secret := range []string{"Bearer", "crm.example", "token"} {
		if strings.Contains(strings.ToLower(err), strings.ToLower(secret)) {
			t.Fatalf("error %q exposes %q", err, secret)
		}
	}
}

func TestLimiterKeyIsolatesWorkspacesAtSameOrigin(t *testing.T) {
	origin, err := ParseOrigin("https://crm.example")
	if err != nil {
		t.Fatal(err)
	}
	c1, err := NewForWorkspace(origin, "secret-token-1", "conn-a", 5*time.Second, nil)
	if err != nil {
		t.Fatal(err)
	}
	c2, err := NewForWorkspace(origin, "secret-token-2", "conn-b", 5*time.Second, nil)
	if err != nil {
		t.Fatal(err)
	}
	k1 := limiterKey(c1.origin.String(), c1.workspaceKey, 42)
	k2 := limiterKey(c2.origin.String(), c2.workspaceKey, 42)
	if k1 == k2 {
		t.Fatalf("expected distinct limiter keys for different workspaces at same origin, got %q", k1)
	}
	// Fallback without explicit workspaceKey uses non-secret digest, never raw token.
	c3, err := NewWithCache(origin, "super-secret-raw-token", 5*time.Second, nil)
	if err != nil {
		t.Fatal(err)
	}
	k3 := limiterKey(c3.origin.String(), c3.workspaceKey, 42)
	if strings.Contains(k3, "super-secret-raw-token") || c3.workspaceKey == "" {
		t.Fatalf("expected hashed fallback workspaceKey, got %q", k3)
	}
}
