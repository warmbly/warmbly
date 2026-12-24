package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"

	"github.com/spf13/cobra"

	"github.com/warmbly/warmbly/internal/cli/api"
	"github.com/warmbly/warmbly/internal/cli/output"
	"github.com/warmbly/warmbly/internal/models"
)

func mailboxCommands(f *Factory) []*cobra.Command {
	return []*cobra.Command{newMailboxConnectCmd(f)}
}

func newMailboxConnectCmd(f *Factory) *cobra.Command {
	link := models.NewClientConnectLink{}
	cmd := &cobra.Command{
		Use:   "connect",
		Short: "Get a link that connects mailboxes, with no sign-in needed",
		Long: `Create a link that connects mailboxes to this workspace.

Whoever opens it signs in to their own mail provider, so no password passes
through the CLI and they need no Warmbly account. Anyone holding the link can
use it until it expires, so send it only to the mailbox's owner. The URL is
shown once.`,
		Example: `  $ warmbly mailbox connect
  $ warmbly mailbox connect --provider gmail --max 1
  $ warmbly mailbox connect --label "Acme sales team" --max 20 --days 14`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			client, err := f.Client()
			if err != nil {
				return err
			}
			body, err := json.Marshal(link)
			if err != nil {
				return err
			}
			resp, err := client.Do(c.Context(), api.Request{Method: http.MethodPost, Path: "/emails/client-links", Body: body})
			var apiErr *api.Error
			if errors.As(err, &apiErr) && apiErr.Code == "client_links_unavailable" {
				return fmt.Errorf("this instance has no address for connect links (PORTAL_DOMAIN). Connect the mailbox in the dashboard: `warmbly browse mailboxes`.")
			}
			if err != nil {
				return err
			}
			printer := f.Printer()
			if printer.JSON || printer.Template != "" || !f.IO.IsStdoutTTY() {
				return printer.Print(resp.Body, output.Table{})
			}
			var out models.CreatedClientConnectLink
			if err := json.Unmarshal(resp.Body, &out); err != nil {
				return err
			}
			f.IO.Println(out.URL)
			f.IO.Errorln(f.IO.Gray(fmt.Sprintf("Open it to connect up to %d mailboxes, until %s. `warmbly mailbox list` shows them once connected.",
				out.Link.MaxMailboxes, out.Link.ExpiresAt.Local().Format("2 Jan 2006"))))
			return nil
		},
	}
	cmd.Flags().StringSliceVar(&link.Providers, "provider", []string{"gmail", "outlook", "smtp_imap"}, "What may be connected: gmail, outlook, smtp_imap, vendor")
	cmd.Flags().IntVar(&link.MaxMailboxes, "max", 5, "How many mailboxes the link may connect")
	cmd.Flags().IntVar(&link.ExpiresInDays, "days", models.ClientConnectLinkDefaultDays, "Days until the link expires")
	cmd.Flags().StringVar(&link.Label, "label", "", "A name for the link in the dashboard")
	cmd.Flags().BoolVar(&link.Warmup, "warmup", false, "Start warmup on each mailbox as it connects")
	return cmd
}
