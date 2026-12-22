package graphkitworkspace

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"golang.org/x/sync/errgroup"

	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

type SocialAccounts interface {
	RecordLinkedAccounts(context.Context, uuid.UUID, repository.SocialSource, []graphkit.SocialAccount) error
	RecordActionReceipt(context.Context, uuid.UUID, uuid.UUID, *graphkit.Action) error
	RepairActionContacts(context.Context, uuid.UUID, repository.SocialSource) error
	ApplySocialEvent(context.Context, uuid.UUID, graphkit.Event) error
	ReconcileLinked(context.Context) error
}

type MailboxEvents interface {
	ApplyLinkedEvent(context.Context, uuid.UUID, graphkit.Event) error
}

// AcceptEvent separates the operator's webhook from the workspace's private event stream.
func (s *Service) AcceptEvent(ctx context.Context, orgID uuid.UUID, ev graphkit.Event, area repository.GraphKitAccess) (repository.SocialSource, bool, error) {
	if s == nil {
		return repository.SocialSource{}, true, nil
	}
	c, err := s.connection(ctx, orgID, area)
	if err != nil {
		return repository.SocialSource{}, false, err
	}
	if c == nil {
		return repository.SocialSource{}, ev.AccountExternalID != nil && *ev.AccountExternalID == orgID.String(), nil
	}
	return c.SocialSource(), c.Active && ev.Livemode && ev.AccountExternalID != nil && *ev.AccountExternalID == c.ConnectionID.String(), nil
}

// Existing social accounts need no new sign-in and may predate the first event.
func (s *Service) SyncAccounts(ctx context.Context, orgID uuid.UUID, social SocialAccounts) error {
	c, err := s.Repo.Social(ctx, orgID)
	if err != nil || c == nil || !c.Social || !c.Active || c.Synced {
		return err
	}
	client, err := s.client(ctx, c)
	if err != nil {
		return err
	}
	cursor := ""
	for {
		page, err := client.ListSocialAccounts(ctx, orgID.String(), "", cursor, 100)
		if err != nil {
			return err
		}
		if err := social.RecordLinkedAccounts(ctx, orgID, c.SocialSource(), page.Data); err != nil {
			return err
		}
		if !page.Pagination.HasMore {
			return s.Repo.MarkSynced(ctx, c)
		}
		if page.Pagination.NextCursor == "" || page.Pagination.NextCursor == cursor {
			return ErrBinding
		}
		cursor = page.Pagination.NextCursor
	}
}

func (s *Service) Start(ctx context.Context, social SocialAccounts, mailboxes MailboxEvents) {
	jobrun.Loop(ctx, "graphkit_workspace_sync", time.Minute, true, func(ctx context.Context) error {
		after := uuid.Nil
		var result error
		for {
			ids, err := s.Repo.Page(ctx, after)
			if err != nil {
				return err
			}
			if len(ids) == 0 {
				break
			}
			var batch errgroup.Group
			batch.SetLimit(8)
			for _, id := range ids {
				if ctx.Err() != nil {
					break
				}
				batch.Go(func() error {
					tctx, cancel := context.WithTimeout(ctx, 40*time.Second)
					defer cancel()
					err := s.sync(tctx, id, social, mailboxes)
					if err != nil {
						log.Warn().Err(err).Str("org_id", id.String()).Msg("graphkit: workspace sync will retry")
					}
					return err
				})
			}
			if err := batch.Wait(); err != nil {
				result = err
			}
			if ctx.Err() != nil {
				return ctx.Err()
			}
			after = ids[len(ids)-1]
		}
		if after != uuid.Nil {
			return errors.Join(result, social.ReconcileLinked(ctx))
		}
		return result
	})
}

func (s *Service) sync(ctx context.Context, orgID uuid.UUID, social SocialAccounts, mailboxes MailboxEvents) error {
	c, err := s.Repo.Get(ctx, orgID)
	if err != nil {
		return err
	}
	if c != nil {
		err = s.syncConnection(ctx, c, social, mailboxes)
		if c.Social {
			return err
		}
	}
	only, readErr := s.Repo.Social(ctx, orgID)
	if readErr != nil || only == nil || !only.SocialOnly {
		return errors.Join(err, readErr)
	}
	return errors.Join(err, s.syncConnection(ctx, only, social, mailboxes))
}

func (s *Service) syncConnection(ctx context.Context, c *repository.GraphKitWorkspace, social SocialAccounts, mailboxes MailboxEvents) error {
	if !c.Active && !c.Retired {
		return nil
	}
	client, err := s.client(ctx, c)
	if err != nil {
		return err
	}
	if c.Retired {
		return s.disconnect(ctx, c, client)
	}
	if c.Social && !c.Synced {
		err = s.SyncAccounts(ctx, c.OrgID, social)
	}
	if err == nil {
		err = s.syncEvents(ctx, c, client, social, mailboxes)
	}
	if err == nil && c.Social {
		err = social.RepairActionContacts(ctx, c.OrgID, c.SocialSource())
	}
	if err == nil && (c.Social || !c.SocialOnly) {
		err = s.syncReceipts(ctx, c, client, social)
	}
	if ge, ok := graphkit.AsError(err); ok && ge.Status == http.StatusUnauthorized && ge.Code == "warmbly_disconnected" {
		// GraphKit commits its 12-second binding transaction after our response. Retry a fresh link next tick.
		if !c.SocialOnly && time.Since(c.UpdatedAt) < time.Minute {
			return nil
		}
		return s.release(ctx, c, repository.GraphKitAll, &c.UpdatedAt)
	}
	return err
}

// The receipt always belongs to the original action, even after fresh authorization.
func (s *Service) syncReceipts(ctx context.Context, c *repository.GraphKitWorkspace, client *graphkit.Client, social SocialAccounts) error {
	rows, err := s.Repo.ClaimReceipts(ctx, c, 25)
	if err != nil {
		return err
	}
	var result error
	for _, row := range rows {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if row.ConnectionID != c.ConnectionID {
			// Historical reads require the same live social grant throughout the batch.
			current, err := s.Repo.Social(ctx, c.OrgID)
			if err != nil {
				return err
			}
			if current == nil || !current.Active || current.SocialSource() != c.SocialSource() || !current.UpdatedAt.Equal(c.UpdatedAt) {
				return ErrInactive
			}
		}
		a, err := readReceipt(ctx, client, c, row)
		if err != nil {
			if ge, ok := graphkit.AsError(err); ok && (ge.Status == http.StatusUnauthorized || ge.Status == http.StatusTooManyRequests) {
				return err
			}
		} else if a == nil {
			err = s.Repo.ReceiptAbsent(ctx, c, row)
		} else {
			err = social.RecordActionReceipt(ctx, c.OrgID, row.ConnectionID, a)
		}
		if err != nil {
			result = errors.Join(result, err)
		}
	}
	return result
}

func readReceipt(ctx context.Context, client *graphkit.Client, c *repository.GraphKitWorkspace, row repository.GraphKitReceipt) (*graphkit.Action, error) {
	if row.ConnectionID != c.ConnectionID {
		if !c.Social || row.ConnectionID == uuid.Nil || row.Reference == "" {
			return nil, ErrBinding
		}
		a, err := client.WarmblyReceipt(ctx, c.OrgID.String(), row.ConnectionID.String(), row.Reference, row.ActionID)
		if err != nil || a == nil {
			return nil, err
		}
		if a.ID == "" || a.AccountID == "" || a.Reference == nil || *a.Reference != row.Reference || row.ActionID != nil && *row.ActionID != a.ID {
			return nil, ErrBinding
		}
		return a, nil
	}
	if row.ActionID != nil {
		a, err := client.GetAction(ctx, c.OrgID.String(), *row.ActionID)
		if ge, ok := graphkit.AsError(err); ok && ge.Code == graphkit.CodeNotFound {
			return nil, nil
		}
		if err == nil && (a == nil || a.ID != *row.ActionID) {
			return nil, ErrBinding
		}
		return a, err
	}
	if row.Reference == "" {
		return nil, ErrBinding
	}
	return graphkit.ActionByReference(ctx, client, c.OrgID.String(), row.Reference)
}

// Revocation is effective locally before the network call. The regular sync retries delivery.
func (s *Service) Revoke(ctx context.Context, orgID uuid.UUID) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	c, err := s.Repo.Get(ctx, orgID)
	if err != nil || c == nil || !c.Retired {
		return
	}
	client, err := s.client(ctx, c)
	if err == nil {
		err = s.disconnect(ctx, c, client)
	}
	if err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("graphkit: disconnect will retry")
	}
}

func (s *Service) disconnect(ctx context.Context, c *repository.GraphKitWorkspace, client *graphkit.Client) error {
	key := "disconnect:" + c.ConnectionID.String()
	call := client.DisconnectWorkspace
	if c.SocialOnly {
		call = client.Unlink
	}
	if err := call(ctx, c.OrgID.String(), key); err != nil {
		if ge, ok := graphkit.AsError(err); !ok || ge.Code != "warmbly_disconnected" {
			return err
		}
	}
	return s.release(ctx, c, repository.GraphKitAll, nil)
}

func (s *Service) syncEvents(ctx context.Context, c *repository.GraphKitWorkspace, client *graphkit.Client, social SocialAccounts, mailboxes MailboxEvents) error {
	for range 10 {
		page, err := client.Events(ctx, c.Cursor, 100)
		if err != nil {
			if ge, ok := graphkit.AsError(err); ok && c.Cursor != "" && ge.Status == http.StatusBadRequest {
				return s.Repo.SetCursor(ctx, c, "")
			}
			return err
		}
		for _, ev := range page.Data {
			if !ev.Livemode || ev.AccountExternalID == nil || *ev.AccountExternalID != c.ConnectionID.String() {
				return ErrBinding
			}
			switch {
			case c.Social && ev.Type == graphkit.EventSocialUpdated:
				// A link may have been restored after the event was queued.
				current, readErr := client.SocialWorkspace(ctx, c.OrgID.String())
				if readErr != nil {
					return readErr
				}
				if current.Mode != graphkit.SocialModeLinked {
					err = s.release(ctx, c, repository.GraphKitSocial, &c.UpdatedAt)
				}
			case c.Mailboxes && ev.Type == graphkit.EventMailboxLinkUpdated:
				current, readErr := client.GetMailboxLink(ctx, c.OrgID.String())
				if readErr != nil {
					return readErr
				}
				if current.Status != graphkit.MailboxLinkLinked {
					err = s.release(ctx, c, repository.GraphKitMailboxes, &c.UpdatedAt)
				}
			case !c.Social && ev.Type == graphkit.EventSocialActionUpdated:
				// A receipt on this authenticated page can follow the link-ended event.
				var action graphkit.Action
				if json.Unmarshal(ev.Data, &action) == nil {
					err = social.RecordActionReceipt(ctx, c.OrgID, c.ConnectionID, &action)
				}
			case c.Social && strings.HasPrefix(ev.Type, "social."):
				err = social.ApplySocialEvent(ctx, c.OrgID, ev)
			case c.Mailboxes && (strings.HasPrefix(ev.Type, "mailbox_link.") || strings.HasPrefix(ev.Type, "linked_mailbox.")):
				err = mailboxes.ApplyLinkedEvent(ctx, c.OrgID, ev)
			}
			if err != nil {
				return err
			}
		}
		if len(page.Data) == 0 {
			return nil
		}
		next := page.Data[len(page.Data)-1].ID
		if next == "" || next == c.Cursor {
			return ErrBinding
		}
		if err := s.Repo.SetCursor(ctx, c, next); err != nil {
			return err
		}
		if !page.Pagination.HasMore {
			return nil
		}
		c.Cursor = next
	}
	return nil
}
