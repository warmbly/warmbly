package goog

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/warmbly/warmbly/internal/models"
	"google.golang.org/api/gmail/v1"
	"google.golang.org/api/googleapi"
)

// ErrStop is returned by a callback to end the walk now; FetchHistory then
// returns the checkpoint reached so far and a nil error.
var ErrStop = errors.New("goog: stop")

var errHistoryIncomplete = errors.New("goog: history pass incomplete")

var ErrHistoryExpired = errors.New("goog: history expired; resynchronization required")

var ErrPageTokenExpired = errors.New("goog: messages.list page token expired")

var ErrRecoveryPageExpired = ErrPageTokenExpired

// historyPagesPerPass bounds one walk. A mailbox that has fallen far behind
// (or is held by fair use, so the checkpoint cannot advance) is caught up
// over several ticks instead of one unbounded pass.
const historyPagesPerPass = 10

// FetchHistory walks Gmail's history from lastHistoryID and returns the new
// checkpoint. A zero lastHistoryID means the mailbox has no baseline yet, which
// history.list cannot serve: startHistoryId=0 is rejected with "Requested
// entity was not found". Read the mailbox's current historyId instead and
// return it as the baseline; the backfill imports what came before.
//
// The checkpoint only moves past a history record once everything in it was
// stored. OnMessageAdded reports false for a message it left on the server
// (fair use), which pins the checkpoint before that record while the walk
// continues, so later records that are admitted (a reply, say) still land and
// the deferred ones are re-offered next tick.
func (c *Client) FetchHistory(ctx context.Context, lastHistoryID uint64) (uint64, error) {
	checkpoint, _, err := c.FetchHistoryPass(ctx, lastHistoryID)
	return checkpoint, err
}

// FetchHistoryPass distinguishes a bounded or pinned walk from full live catch-up.
func (c *Client) FetchHistoryPass(ctx context.Context, lastHistoryID uint64) (uint64, bool, error) {
	checkpoint, err := c.fetchHistory(ctx, lastHistoryID)
	if errors.Is(err, errHistoryIncomplete) {
		return checkpoint, false, nil
	}
	return checkpoint, err == nil, err
}

func (c *Client) fetchHistory(ctx context.Context, lastHistoryID uint64) (uint64, error) {
	if lastHistoryID == 0 {
		return c.HistoryBaseline(ctx)
	}

	call := c.srv.Users.History.List("me").MaxResults(500).StartHistoryId(lastHistoryID) // It does not include the record that has that exact HistoryID

	checkpoint := lastHistoryID
	pinned := false

	for page := 0; page < historyPagesPerPass; page++ {
		resp, err := call.Context(ctx).Do()
		if err != nil {
			var apiErr *googleapi.Error
			if errors.As(err, &apiErr) && apiErr.Code == 404 {
				return checkpoint, ErrHistoryExpired
			}
			return checkpoint, fmt.Errorf("gmail history.list: %w", HandleError(err))
		}

		if c.OnHistoryPage != nil && len(resp.History) > 0 {
			c.OnHistoryPage(ctx, historyMessageIDs(resp.History))
		}
		for _, h := range resp.History {
			complete := true
			for _, m := range h.MessagesAdded {
				if m.Message == nil {
					continue
				}
				added, err := c.OnMessageAdded(ctx, m.Message.Id, m.Message.ThreadId)
				if errors.Is(err, ErrStop) {
					return checkpoint, errHistoryIncomplete
				}
				if err != nil {
					return checkpoint, err
				}
				if !added {
					complete = false
				}
			}
			// A record that names no message has nothing to act on.
			for _, m := range h.MessagesDeleted {
				if m.Message == nil {
					continue
				}
				if err := c.OnMessageRemove(ctx, m.Message.Id); err != nil {
					return checkpoint, err
				}
			}
			for _, m := range h.LabelsAdded {
				if m.Message == nil {
					continue
				}
				if err := c.OnLabelAdd(ctx, m.Message.Id, m.LabelIds, m.Message.LabelIds); err != nil {
					return checkpoint, err
				}
			}
			for _, m := range h.LabelsRemoved {
				if m.Message == nil {
					continue
				}
				if err := c.OnLabelRemove(ctx, m.Message.Id, m.LabelIds, m.Message.LabelIds); err != nil {
					return checkpoint, err
				}
			}
			if !complete {
				pinned = true
			}
			if !pinned {
				checkpoint = h.Id
			}
		}
		if resp.NextPageToken == "" {
			if !pinned {
				checkpoint = resp.HistoryId
				return checkpoint, nil
			}
			return checkpoint, errHistoryIncomplete
		}
		call.PageToken(resp.NextPageToken)
	}

	return checkpoint, errHistoryIncomplete
}

// historyMessageIDs lists every message a history page reports on, once each.
func historyMessageIDs(records []*gmail.History) []string {
	seen := map[string]bool{}
	var ids []string
	add := func(m *gmail.Message) {
		if m != nil && m.Id != "" && !seen[m.Id] {
			seen[m.Id] = true
			ids = append(ids, m.Id)
		}
	}
	for _, h := range records {
		for _, m := range h.MessagesAdded {
			add(m.Message)
		}
		for _, m := range h.MessagesDeleted {
			add(m.Message)
		}
		for _, m := range h.LabelsAdded {
			add(m.Message)
		}
		for _, m := range h.LabelsRemoved {
			add(m.Message)
		}
	}
	return ids
}

func (c *Client) HistoryBaseline(ctx context.Context) (uint64, error) {
	profile, err := c.srv.Users.GetProfile("me").Context(ctx).Do()
	if err != nil {
		return 0, fmt.Errorf("gmail profile.get: %w", HandleError(err))
	}
	if profile.HistoryId == 0 {
		return 0, errors.New("goog: profile returned an empty history baseline")
	}
	return profile.HistoryId, nil
}

// GetMessage hydrates one message in full. Returns nil, nil when Gmail no
// longer has it (deleted between the history event and now).
func (c *Client) GetMessage(ctx context.Context, id string) (*models.EmailMessageData, error) {
	full, err := c.srv.Users.Messages.Get("me", id).Format("full").Context(ctx).Do()
	if err != nil {
		var gerr *googleapi.Error
		if errors.As(err, &gerr) && gerr.Code == 404 {
			return nil, nil
		}
		return nil, HandleError(err)
	}
	return GmailMessageToEmailData(full), nil
}

// MessageLabels returns a message's current label ids. found is false when
// Gmail no longer has the message.
func (c *Client) MessageLabels(ctx context.Context, id string) (labels []string, found bool, err error) {
	msg, err := c.srv.Users.Messages.Get("me", id).Format("minimal").Context(ctx).Do()
	if err != nil {
		var gerr *googleapi.Error
		if errors.As(err, &gerr) && gerr.Code == 404 {
			return nil, false, nil
		}
		return nil, false, HandleError(err)
	}
	return msg.LabelIds, true, nil
}

// ListLabelMessages is one page of the ids of messages carrying labelID,
// matched per message rather than per thread, narrowed by q.
func (c *Client) ListLabelMessages(ctx context.Context, labelID, q, pageToken string, max int64) ([]string, string, error) {
	call := c.srv.Users.Messages.List("me").LabelIds(labelID).MaxResults(max).Context(ctx)
	if q != "" {
		call = call.Q(q)
	}
	if pageToken != "" {
		call = call.PageToken(pageToken)
	}
	resp, err := call.Do()
	if err != nil {
		return nil, "", HandleError(err)
	}
	ids := make([]string, 0, len(resp.Messages))
	for _, m := range resp.Messages {
		if m != nil && m.Id != "" {
			ids = append(ids, m.Id)
		}
	}
	return ids, resp.NextPageToken, nil
}

// ListMessages is one page of the backfill: message ids matching q, newest
// first, and the token for the next page ("" when the query is exhausted).
func (c *Client) ListMessages(ctx context.Context, q, pageToken string, max int64) ([]string, string, error) {
	return c.listMessages(ctx, q, pageToken, max, false)
}

func (c *Client) ListRecoveryMessages(ctx context.Context, q, pageToken string, max int64) ([]string, string, error) {
	return c.listMessages(ctx, q, pageToken, max, true)
}

func (c *Client) listMessages(ctx context.Context, q, pageToken string, max int64, includeSpamTrash bool) ([]string, string, error) {
	call := c.srv.Users.Messages.List("me").Q(q).IncludeSpamTrash(includeSpamTrash).MaxResults(max).Context(ctx)
	if pageToken != "" {
		call = call.PageToken(pageToken)
	}
	resp, err := call.Do()
	if err != nil {
		var apiErr *googleapi.Error
		if pageToken != "" && errors.As(err, &apiErr) && apiErr.Code == 400 && strings.Contains(strings.ReplaceAll(strings.ToLower(apiErr.Message), " ", ""), "invalidpagetoken") {
			return nil, "", ErrPageTokenExpired
		}
		return nil, "", fmt.Errorf("gmail messages.list: %w", HandleError(err))
	}
	ids := make([]string, 0, len(resp.Messages))
	for _, m := range resp.Messages {
		if m != nil && m.Id != "" {
			ids = append(ids, m.Id)
		}
	}
	return ids, resp.NextPageToken, nil
}
