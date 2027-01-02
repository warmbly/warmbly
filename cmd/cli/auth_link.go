package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/cli/api"
	"github.com/warmbly/warmbly/internal/cli/config"
	"github.com/warmbly/warmbly/internal/cli/iostreams"
)

// Signing in with a link passed on to someone else: one command prints it and
// returns, and `--wait` finishes once its owner approved.

// approvalWait bounds one `--wait`, so it ends inside the time an agent's shell allows a command.
const approvalWait = 90 * time.Second

// startLinkLogin opens the approval for the named scopes and returns without waiting for it.
func startLinkLogin(ctx context.Context, f *Factory, host, base string, scopes uint64) error {
	name := "Warmbly CLI"
	if !f.IO.IsStdinTTY() {
		name = "AI agent"
	}
	machine, _ := os.Hostname()
	start, err := startDeviceFlow(ctx, anonymousClient(f, base), name, machine, scopes)
	if err != nil {
		return err
	}
	p := pendingLogin(host, base, start)
	if err := p.Save(); err != nil {
		return err
	}
	return printPendingLogin(f, p)
}

func pendingLogin(host, base string, start *deviceStart) *config.PendingLogin {
	return &config.PendingLogin{
		Host: host, APIURL: base,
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
	p := pendingLogin(r.Host, r.APIURL, start)
	if r.Entry != nil {
		p.Email, p.Replaces = r.Entry.User, r.Entry.APIKeyID
	}
	if err := p.Save(); err != nil {
		return err
	}
	return printPendingLogin(f, p)
}

// printPendingLogin tells an agent what to relay and how to finish.
func printPendingLogin(f *Factory, p *config.PendingLogin) error {
	io := f.IO
	if f.JSONOut {
		out, err := json.MarshalIndent(map[string]any{
			"status":       "pending",
			"host":         p.Host,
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

// finishPendingLogin is the second command, run after the approval.
func finishPendingLogin(ctx context.Context, f *Factory) error {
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
		return fmt.Errorf("no sign-in is waiting, or it expired. Start one with `warmbly auth login --no-wait`.")
	}

	entry, err := waitForApproval(ctx, f, p, approvalWait)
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
