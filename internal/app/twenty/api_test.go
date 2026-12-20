package twenty

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"

	twentyrest "github.com/warmbly/warmbly/internal/pkg/twentyrest"
)

func testClient(t *testing.T, handler http.Handler) *Client {
	t.Helper()
	server := httptest.NewTLSServer(handler)
	t.Cleanup(server.Close)
	origin, err := twentyrest.ParseOrigin("https://fixture.test:8443")
	if err != nil {
		t.Fatal(err)
	}
	fixtureURL := server.URL
	httpClient := &http.Client{Transport: rewriteTransport{
		base:      fixtureURL,
		transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}},
	}} // fixture only
	rest, err := twentyrest.NewForTest(origin, "fixture-token", httpClient)
	if err != nil {
		t.Fatal(err)
	}
	return &Client{rest: rest}
}

type rewriteTransport struct {
	base      string
	transport http.RoundTripper
}

func (t rewriteTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	copy := r.Clone(r.Context())
	base, _ := http.NewRequest(http.MethodGet, t.base, nil)
	copy.URL.Scheme = base.URL.Scheme
	copy.URL.Host = base.URL.Host
	return t.transport.RoundTrip(copy)
}

func TestPeopleEnvelopeAndNestedFields(t *testing.T) {
	id := uuid.New()
	client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			var input PersonCreate
			if err := json.NewDecoder(r.Body).Decode(&input); err != nil {
				t.Fatalf("decode create input: %v", err)
			}
			if input.ID == nil || *input.ID != id {
				t.Fatalf("reserved id was not sent: %+v", input)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"createPerson": map[string]any{
				"id": id.String(), "name": map[string]string{"firstName": "Ada"},
				"emails": map[string]any{"primaryEmail": "ada@example.test", "additionalEmails": []string{"ada+alt@example.test"}},
			}}})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"data": map[string]any{"people": []any{
				map[string]any{
					"id": id.String(), "name": map[string]string{"firstName": "Ada", "lastName": "Lovelace"},
					"emails": map[string]any{"primaryEmail": "ada@example.test", "additionalEmails": []string{"ada+alt@example.test"}},
					"phones": map[string]any{"primaryPhoneNumber": "+1 555 0100", "additionalPhones": []any{}},
				},
			}},
			"pageInfo": map[string]any{"hasNextPage": false},
		})
	}))
	page, err := client.ListPeople(context.Background(), 60, "")
	if err != nil || len(page.Data.People) != 1 {
		t.Fatalf("list people: %+v %v", page, err)
	}
	person := page.Data.People[0]
	if person.ID != id || person.Name.FirstName != "Ada" || person.Emails.PrimaryEmail != "ada@example.test" || len(person.Emails.AdditionalEmails) != 1 || person.Phones.PrimaryPhoneNumber != "+1 555 0100" {
		t.Fatalf("nested person fields lost: %+v", person)
	}
	created, err := client.CreatePerson(context.Background(), PersonCreate{ID: &id, Emails: PersonEmails{PrimaryEmail: "ada@example.test"}})
	if err != nil || created.ID != id {
		t.Fatalf("create envelope: %+v %v", created, err)
	}
}

func TestGetPersonReadsExactID(t *testing.T) {
	id := uuid.New()
	client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || !strings.HasSuffix(r.URL.Path, "/people/"+id.String()) {
			t.Fatalf("unexpected exact person route: %s %s", r.Method, r.URL.Path)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"person": map[string]any{
			"id":     id.String(),
			"emails": map[string]any{"primaryEmail": "ada@example.test"},
		}}})
	}))
	person, err := client.GetPerson(context.Background(), id)
	if err != nil || person.ID != id {
		t.Fatalf("exact person read: %+v %v", person, err)
	}
}

func TestFindPersonByPrimaryEmailRefusesAmbiguity(t *testing.T) {
	ids := []uuid.UUID{uuid.New(), uuid.New()}
	client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		people := []map[string]any{
			{"id": ids[0].String(), "emails": map[string]any{"primaryEmail": "same@example.test"}},
			{"id": ids[1].String(), "emails": map[string]any{"primaryEmail": "SAME@example.test"}},
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"people": people}, "pageInfo": map[string]any{"hasNextPage": false}})
	}))
	person, err := client.FindPersonByPrimaryEmail(context.Background(), " same@example.test ")
	if person != nil || err == nil || !strings.Contains(err.Error(), "multiple") {
		t.Fatalf("ambiguity was not refused: %+v %v", person, err)
	}
}

func TestFindPersonByPrimaryEmailBoundsCursorAndDoesNotUseAdditional(t *testing.T) {
	calls := 0
	client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		_ = json.NewEncoder(w).Encode(map[string]any{
			"data": map[string]any{"people": []any{
				map[string]any{"id": uuid.New().String(), "emails": map[string]any{"primaryEmail": "other@example.test", "additionalEmails": []string{"wanted@example.test"}}},
			}},
			"pageInfo": map[string]any{"hasNextPage": true, "endCursor": "same"},
		})
	}))
	person, err := client.FindPersonByPrimaryEmail(context.Background(), "wanted@example.test")
	if person != nil || err == nil || calls != 2 {
		t.Fatalf("cursor or additional-email behavior incorrect: %+v %v calls=%d", person, err, calls)
	}
}

func TestPeopleLookupRequiresExplicitCompletePage(t *testing.T) {
	for _, fixture := range []struct {
		name, body string
		valid      bool
	}{
		{"empty", ``, false},
		{"missing people", `{"data":{},"pageInfo":{"hasNextPage":false}}`, false},
		{"null people", `{"data":{"people":null},"pageInfo":{"hasNextPage":false}}`, false},
		{"missing pagination", `{"data":{"people":[]}}`, false},
		{"partial error", `{"data":{"people":[]},"pageInfo":{"hasNextPage":false},"errors":[{}]}`, false},
		{"nonterminal empty", `{"data":{"people":[]},"pageInfo":{"hasNextPage":true,"endCursor":"next"}}`, false},
		{"complete empty", `{"data":{"people":[]},"pageInfo":{"hasNextPage":false}}`, true},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(fixture.body))
			}))
			person, err := client.FindPersonByPrimaryEmail(context.Background(), "person@example.test")
			if person != nil || (err == nil) != fixture.valid {
				t.Fatalf("lookup returned person=%v, err=%v; expected valid=%t", person, err, fixture.valid)
			}
		})
	}
}

func TestCreatePersonRejectsReservedIDMismatch(t *testing.T) {
	reserved := uuid.New()
	returned := uuid.New()
	client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"createPerson": map[string]any{"id": returned.String()}}})
	}))
	if _, err := client.CreatePerson(context.Background(), PersonCreate{ID: &reserved}); err == nil {
		t.Fatal("mismatched reserved id was accepted")
	}
}

func TestValidatePersonID(t *testing.T) {
	want, got := uuid.New(), uuid.New()
	if err := validatePersonID(Person{ID: got}, want); err == nil {
		t.Fatal("mismatched response id was accepted")
	}
}
