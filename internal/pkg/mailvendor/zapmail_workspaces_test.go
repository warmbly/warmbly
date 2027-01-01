package mailvendor

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"reflect"
	"testing"
)

// zapmailWorkspacesPage is a GET /v2/workspaces body shaped like
// https://docs.zapmail.ai/list-workspaces-33940339e0.md: the current workspace apart, the others in workspaces.
func zapmailWorkspacesPage(page, totalPages int, others string) string {
	return fmt.Sprintf(`{"status":200,"message":"Workspaces fetched successfully","data":{"totalSearchedCount":3,"currentPage":%d,"nextPage":%d,"totalPages":%d,"totalWorkspacesCount":3,
		"currentWorkspace":{"id":"ws-cur","name":"Primary","user_id":"u1","domainCountGoogle":"6","billingDetails":null,"role":"OWNER"},
		"workspaces":[%s]}}`, page, page+1, totalPages, others)
}

func TestZapmailListWorkspaces(t *testing.T) {
	cur := workspace{ID: "ws-cur", Name: "Primary"}
	cases := []struct {
		name  string
		pages map[string]string
		want  []workspace
		calls int
	}{
		{"current only", map[string]string{"1": zapmailWorkspacesPage(1, 1, "")}, []workspace{cur}, 1},
		{"current and others, current repeated", map[string]string{
			"1": zapmailWorkspacesPage(1, 1, `{"id":"ws-a","name":"A","role":"ADMIN"},{"id":"ws-cur","name":"Primary"},{"id":"","name":"no id"}`),
		}, []workspace{cur, {ID: "ws-a", Name: "A"}}, 1},
		{"pages follow totalPages", map[string]string{
			"1": zapmailWorkspacesPage(1, 2, `{"id":"ws-a","name":"A"}`),
			"2": zapmailWorkspacesPage(2, 2, `{"id":"ws-b","name":"B"}`),
			"3": zapmailWorkspacesPage(3, 2, `{"id":"ws-x","name":"never read"}`),
		}, []workspace{cur, {ID: "ws-a", Name: "A"}, {ID: "ws-b", Name: "B"}}, 2},
		{"no totalPages: nextPage until an empty page", map[string]string{
			"1": zapmailWorkspacesPage(1, 0, `{"id":"ws-a","name":"A"}`),
			"2": zapmailWorkspacesPage(2, 0, ""),
		}, []workspace{cur, {ID: "ws-a", Name: "A"}}, 2},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := newRecorder(t, func(w http.ResponseWriter, r *http.Request) {
				writeJSON(w, 200, tc.pages[r.URL.Query().Get("page")])
			})
			c := newTestClient(t, VendorZapmail, fieldsFor(VendorZapmail), srv.URL, nil).(*zapmail)
			got, err := c.listWorkspaces(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("workspaces = %+v, want %+v", got, tc.want)
			}
			reqs := srv.requests()
			if len(reqs) != tc.calls {
				t.Fatalf("calls = %d, want %d", len(reqs), tc.calls)
			}
			for i, r := range reqs {
				if r.Path != "/v2/workspaces" || r.q("page") != fmt.Sprint(i+1) || r.q("limit") != "100" {
					t.Fatalf("request %d = %s page=%s limit=%s", i, r.Path, r.q("page"), r.q("limit"))
				}
				if r.Header.Get("x-workspace-key") != "" {
					t.Fatalf("workspace list sent x-workspace-key")
				}
			}
		})
	}
}

// Verify accepts the documented body and maps the documented bad-key answer to ErrUnauthorized.
func TestZapmailVerify(t *testing.T) {
	ok := newRecorder(t, func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, 200, zapmailWorkspacesPage(1, 1, ""))
	})
	if err := newTestClient(t, VendorZapmail, fieldsFor(VendorZapmail), ok.URL, nil).Verify(context.Background()); err != nil {
		t.Fatalf("Verify = %v", err)
	}
	bad := newRecorder(t, func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusUnauthorized, `{"status":401,"message":"Invalid API key"}`)
	})
	if err := newTestClient(t, VendorZapmail, fieldsFor(VendorZapmail), bad.URL, nil).Verify(context.Background()); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("Verify = %v, want ErrUnauthorized", err)
	}
}

// List reads mailboxes in the current workspace and every other one, each under its own x-workspace-key.
func TestZapmailListAcrossWorkspaces(t *testing.T) {
	srv := newRecorder(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v2/workspaces" {
			writeJSON(w, 200, zapmailWorkspacesPage(1, 1, `{"id":"ws-a","name":"A"}`))
			return
		}
		ws := r.Header.Get("x-workspace-key")
		if r.Header.Get("x-service-provider") != "GOOGLE" {
			writeJSON(w, 200, `{"status":200,"data":{"currentPage":1,"totalPages":1,"domains":[]}}`)
			return
		}
		writeJSON(w, 200, `{"status":200,"data":{"currentPage":1,"totalPages":1,"domains":[{"domain":"`+ws+`.com","mailboxes":[{"id":"m","email":"u@`+ws+`.com","status":"ACTIVE"}]}]}}`)
	})
	got := mustList(t, newTestClient(t, VendorZapmail, fieldsFor(VendorZapmail), srv.URL, nil))
	want := []Mailbox{
		{ID: "ws-cur:m", Email: "u@ws-cur.com", Domain: "ws-cur.com", Provider: ProviderGoogle, Status: "ACTIVE", Workspace: "Primary"},
		{ID: "ws-a:m", Email: "u@ws-a.com", Domain: "ws-a.com", Provider: ProviderGoogle, Status: "ACTIVE", Workspace: "A"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("List = %+v\nwant %+v", got, want)
	}
}
