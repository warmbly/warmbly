package graphkit

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"regexp"
	"testing"
)

func TestPartnerConnectSendsNoCredentialAndNeverRetries(t *testing.T) {
	var calls int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if r.Header.Get("Authorization") != "" || r.Header.Get("Idempotency-Key") != "" {
			t.Errorf("%s carried a credential or key", r.URL.Path)
		}
		switch r.URL.Path {
		case "/connect/sessions":
			var in PartnerConnectInput
			_ = json.NewDecoder(r.Body).Decode(&in)
			if in.CodeChallengeMethod != "S256" || in.CodeChallenge == "" {
				t.Errorf("challenge: %+v", in)
			}
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"object":"connect_session","id":"pcs_1","url":"https://app.graphkit.com/connect/t","status":"pending","mode":"live","expires_at":"2030-01-01T00:00:00Z"}`))
		default:
			w.WriteHeader(http.StatusBadGateway)
		}
	}))
	defer srv.Close()
	c := NewPartnerConnect(srv.URL)
	sess, err := c.CreateConnectSession(context.Background(), PartnerConnectInput{ReturnURL: "https://admin.example.com", CodeChallenge: "x", CodeChallengeMethod: "S256"})
	if err != nil || sess.ID != "pcs_1" || sess.URL == "" {
		t.Fatalf("%+v, %v", sess, err)
	}
	calls = 0
	if _, err := c.ExchangeConnectCode(context.Background(), "pcs_1", "c", "v"); err == nil || calls != 1 {
		t.Fatalf("a failed token call was retried (%d calls) or succeeded: %v", calls, err)
	}
}

func TestCodeVerifierMatchesRFC7636(t *testing.T) {
	v, err := NewCodeVerifier()
	if err != nil || !regexp.MustCompile(`^[A-Za-z0-9._~-]{43,128}$`).MatchString(v) {
		t.Fatalf("%q, %v", v, err)
	}
	// RFC 7636 appendix B.
	if got := CodeChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"); got != "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" {
		t.Fatalf("challenge %s", got)
	}
}
