package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/cli/api"
	"github.com/warmbly/warmbly/internal/cli/config"
	"github.com/warmbly/warmbly/internal/cli/iostreams"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/version"
)

// Signing in with an address: the server emails a code and hands back an
// approval link, and whichever its owner uses first finishes it. At a terminal
// that is one prompt. Without one, it is two commands with the owner in between.

// approvalWait bounds one `--wait`, so it ends inside the time an agent's shell allows a command.
const approvalWait = 90 * time.Second

type emailStart struct {
	deviceStart
	Session string `json:"session"`
}

type emailVerified struct {
	devicePoll
	Created bool `json:"created"`
}

// startEmailLogin asks for the code. A server that will not send one still
// offers the browser approval, so any refusal but a bad address becomes that.
// Scopes 0 leaves the choice to the server, which picks the agent set.
func startEmailLogin(ctx context.Context, f *Factory, host, base, email string, scopes uint64) (*config.PendingLogin, error) {
	client := anonymousClient(f, base)
	name := "Warmbly CLI"
	if !f.IO.IsStdinTTY() {
		name = "AI agent"
	}
	machine, _ := os.Hostname()
	body, err := json.Marshal(struct {
		Email string `json:"email"`
		models.CLIAuthStartRequest
	}{email, models.CLIAuthStartRequest{ClientName: name, Hostname: machine, CLIVersion: version.String(), Scopes: scopes}})
	if err != nil {
		return nil, err
	}

	var start emailStart
	err = client.JSON(ctx, api.Request{Method: http.MethodPost, Path: "/auth/agent/start", Body: body, Anonymous: true}, &start)
	if err != nil {
		// Scopes no code can give are still the owner's to approve; any other 400 is a bad address.
		var apiErr *api.Error
		scopesOnly := errors.As(err, &apiErr) && apiErr.Code == "agent_scopes_unavailable"
		if status := api.StatusOf(err); !scopesOnly && (status == 0 || status == http.StatusBadRequest) {
			return nil, err
		}
		if f.Debug {
			f.IO.Errorf("* no emailed code, using the browser approval: %v\n", err)
		}
		if scopes == 0 {
			scopes = models.AgentSignInScopes
		}
		device, derr := startDeviceFlow(ctx, client, name, machine, scopes)
		if derr != nil {
			return nil, derr
		}
		start = emailStart{deviceStart: *device}
	}

	p := pendingLogin(host, base, email, &start.deviceStart)
	p.Session = start.Session
	return p, nil
}

func pendingLogin(host, base, email string, start *deviceStart) *config.PendingLogin {
	return &config.PendingLogin{
		Host: host, APIURL: base, Email: email,
		DeviceCode: start.DeviceCode, UserCode: start.UserCode,
		ApprovalURL: start.approvalURL(), AppURL: appURLFromVerification(start.VerificationURL),
		Interval:  start.Interval,
		ExpiresAt: time.Now().Add(time.Duration(start.ExpiresIn) * time.Second),
	}
}

// startRefresh opens the approval for wider scopes and returns without waiting for it.
func startRefresh(ctx context.Context, f *Factory, r *config.Resolved, scopeStr string) error {
	scopes, err := parseScopes(scopeStr)
	if err != nil {
		return err
	}
	machine, _ := os.Hostname()
	start, err := startDeviceFlow(ctx, anonymousClient(f, r.APIURL), "Warmbly CLI", machine, scopes)
	if err != nil {
		return err
	}
	p := pendingLogin(r.Host, r.APIURL, "", start)
	if r.Entry != nil {
		p.Email, p.Replaces = r.Entry.User, r.Entry.APIKeyID
	}
	if err := p.Save(); err != nil {
		return err
	}
	return printPendingLogin(f, p)
}

// loginWithEmail finishes a sign-in at a terminal.
func loginWithEmail(ctx context.Context, f *Factory, p *config.PendingLogin) (*config.Host, error) {
	io := f.IO
	if p.Session == "" {
		io.Errorf("\n  %s %s\n\n", io.Gray("Approve at:"), p.ApprovalURL)
		return waitForApproval(ctx, f, p, 0)
	}
	io.Errorf("\n%s Sent a code to %s. No account yet? The code opens one.\n", io.Tick(), io.Bold(p.Email))
	io.Errorf("  %s %s\n\n", io.Gray("Already have an account? Approve at:"), p.ApprovalURL)
	for {
		code, err := io.Input("Code (or press Enter once you have approved)", "")
		if err != nil {
			return nil, err
		}
		if code == "" {
			return waitForApproval(ctx, f, p, 0)
		}
		entry, err := verifyEmailCode(ctx, f, p, code)
		var apiErr *api.Error
		switch {
		case err == nil:
			return entry, nil
		case errors.As(err, &apiErr) && apiErr.Code == "agent_approval_required":
			io.Errorf("%s %s already has an account. Waiting for you to approve at the link above.\n", io.Gray("…"), p.Email)
			return waitForApproval(ctx, f, p, 0)
		case errors.As(err, &apiErr) && apiErr.Code == "agent_code_invalid":
			io.Errorf("%s %s\n", io.Cross(), apiErr.Message)
		default:
			return nil, err
		}
	}
}

// printPendingLogin tells an agent what to relay and how to finish.
func printPendingLogin(f *Factory, p *config.PendingLogin) error {
	io := f.IO
	if f.JSONOut {
		out, err := json.MarshalIndent(map[string]any{
			"status":       "pending",
			"host":         p.Host,
			"email":        p.Email,
			"code_emailed": p.Session != "",
			"approval_url": p.ApprovalURL,
			"expires_at":   p.ExpiresAt.UTC().Format(time.RFC3339),
		}, "", "  ")
		if err != nil {
			return err
		}
		io.Println(string(out))
		return nil
	}

	minutes := int(time.Until(p.ExpiresAt).Round(time.Minute) / time.Minute)
	if p.Session == "" {
		who, ask := p.Email, "Open this link to connect me to Warmbly. You can create an account there if you don't have one:"
		if who == "" {
			who = "the account's owner"
		}
		if p.Replaces != "" {
			ask = "Open this link to approve wider access to your Warmbly workspace. It lists what the key may do:"
		}
		io.Printf("Waiting for %s to approve. Send them this:\n\n  %s\n  %s\n\n", who, ask, p.ApprovalURL)
		io.Printf("Once they have, finish within %d minutes:\n\n  warmbly auth login --wait\n", minutes)
		return nil
	}
	io.Printf("Emailed a code to %s. Send them this:\n\n", p.Email)
	io.Printf("  Warmbly just emailed you a 6-digit code. Read it to me and I'll set up your account.\n")
	io.Printf("  Already have an account? Approve here instead: %s\n\n", p.ApprovalURL)
	io.Printf("Finish within %d minutes with whichever they choose:\n\n", minutes)
	io.Printf("  warmbly auth login --code <code>   they read you the code\n")
	io.Printf("  warmbly auth login --wait          they approved the link\n")
	return nil
}

// finishPendingLogin is the second command: with the code, or after the approval.
func finishPendingLogin(ctx context.Context, f *Factory, code string) error {
	cfg, err := f.Config()
	if err != nil {
		return err
	}
	hosts, err := f.Hosts()
	if err != nil {
		return err
	}
	p, err := config.LoadPendingLogin()
	if err != nil {
		return err
	}
	if p == nil {
		return fmt.Errorf("no sign-in is waiting, or it expired. Start one with `warmbly auth login --email <address>`.")
	}

	var entry *config.Host
	if code == "" {
		entry, err = waitForApproval(ctx, f, p, approvalWait)
	} else {
		if p.Session == "" {
			return fmt.Errorf("no code was emailed for this sign-in. Approve it at %s, then run `warmbly auth login --wait`.", p.ApprovalURL)
		}
		entry, err = verifyEmailCode(ctx, f, p, code)
		var apiErr *api.Error
		if errors.As(err, &apiErr) && apiErr.Code == "agent_code_invalid" {
			return errors.New(apiErr.Message)
		}
		if errors.As(err, &apiErr) && apiErr.Code == "agent_approval_required" {
			// They may have approved already and read out the code as well.
			entry, err = waitForApproval(ctx, f, p, time.Millisecond)
			if errors.Is(err, errStillPending) {
				return fmt.Errorf("%s already has a Warmbly account, so its owner approves this in the browser:\n  %s\nThen run `warmbly auth login --wait`.", p.Email, p.ApprovalURL)
			}
		}
	}
	if errors.Is(err, errStillPending) {
		return fmt.Errorf("not approved yet. The link is still good:\n  %s\nRun `warmbly auth login --wait` again.", p.ApprovalURL)
	}
	if err != nil {
		return err
	}
	old := hosts[p.Host]
	if err := saveSignIn(f, cfg, hosts, p.Host, entry); err != nil {
		return err
	}
	revokeReplaced(ctx, f, old, entry, p.Replaces)
	noteSendingOff(f.IO, entry)
	return nil
}

func verifyEmailCode(ctx context.Context, f *Factory, p *config.PendingLogin, code string) (*config.Host, error) {
	body, err := json.Marshal(map[string]string{"session": p.Session, "device_code": p.DeviceCode, "code": code})
	if err != nil {
		return nil, err
	}
	var out emailVerified
	if err := anonymousClient(f, p.APIURL).JSON(ctx, api.Request{Method: http.MethodPost, Path: "/auth/agent/verify", Body: body, Anonymous: true}, &out); err != nil {
		return nil, err
	}
	if out.Token == "" {
		return nil, errors.New("the sign-in returned no token. Start again with `warmbly auth login --email <address>`.")
	}
	if out.Created {
		f.IO.Errorf("%s Created a Warmbly account for %s\n", f.IO.Tick(), p.Email)
	}
	return hostEntry(ctx, f, p.APIURL, p.AppURL, &out.devicePoll), nil
}

// waitForApproval polls the browser half. limit 0 waits until the code expires.
func waitForApproval(ctx context.Context, f *Factory, p *config.PendingLogin, limit time.Duration) (*config.Host, error) {
	result, err := pollDeviceFlow(ctx, anonymousClient(f, p.APIURL), &deviceStart{
		DeviceCode: p.DeviceCode, UserCode: p.UserCode, Interval: max(p.Interval, 1),
		ExpiresIn: int(time.Until(p.ExpiresAt) / time.Second),
	}, limit)
	if err != nil {
		return nil, err
	}
	return hostEntry(ctx, f, p.APIURL, p.AppURL, result), nil
}

func anonymousClient(f *Factory, base string) *api.Client {
	client := api.New(base, "", UserAgent())
	if f.Debug {
		client.Debug = f.IO.ErrOut
	}
	return client
}

// noteSendingOff points at how sending is added, for a sign-in that left it out.
func noteSendingOff(io *iostreams.IOStreams, entry *config.Host) {
	for _, s := range entry.Scopes {
		if strings.EqualFold(s, "SEND_CAMPAIGNS") {
			return
		}
	}
	io.Errorln(io.Gray("  This key cannot start campaigns yet. `warmbly auth refresh --scopes full --no-wait` gives a link where the owner allows it."))
}
