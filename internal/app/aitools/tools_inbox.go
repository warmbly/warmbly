package aitools

import (
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

// Unified-inbox action tools (no outbound send). Each reuses requireUnibox so a
// tool can never touch inbox data an org without an active trial/paid plan would
// be refused, and runs under the caller's user/org.
func (d Deps) registerInboxActionTools(r *Registry) {
	r.Register(Tool{
		Name:        "mark_thread_seen",
		Description: "Mark a thread seen (every message) or unseen (its newest received message, as in Gmail).",
		InputSchema: objectSchema(map[string]any{
			"thread_id": strProp("The thread id."),
			"seen":      boolProp("true to mark seen (default), false to mark unseen."),
		}, "thread_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.markThreadSeen,
	})

	r.Register(Tool{
		Name:        "set_thread_labels",
		Description: "Replace a conversation thread's label set (labels are called categories in the API). Pass the full desired set; an empty list clears labels.",
		InputSchema: objectSchema(map[string]any{
			"thread_id":    strProp("The thread id."),
			"category_ids": arrProp("Category (label) UUIDs to apply.", strProp("Category UUID.")),
		}, "thread_id", "category_ids"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.setThreadLabels,
	})

	r.Register(Tool{
		Name:        "snooze_thread",
		Description: "Hide a thread from the inbox until a given time.",
		InputSchema: objectSchema(map[string]any{
			"thread_id":     strProp("The thread id."),
			"snoozed_until": strProp("When the thread should reappear, RFC3339 (e.g. 2026-07-25T09:00:00Z)."),
		}, "thread_id", "snoozed_until"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.snoozeThread,
	})

	r.Register(Tool{
		Name:        "unsnooze_thread",
		Description: "Remove a thread's snooze so it returns to the inbox now.",
		InputSchema: objectSchema(map[string]any{
			"thread_id": strProp("The thread id."),
		}, "thread_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.unsnoozeThread,
	})

	r.Register(Tool{
		Name: "move_threads",
		Description: "File whole conversations into archive or trash, or back into the inbox, on Warmbly and in the mailboxes themselves. " +
			"Up to 500 threads a call; thread ids come from list_threads.",
		InputSchema: objectSchema(map[string]any{
			"thread_ids": arrProp("The thread ids to move, at most 500.", strProp("Thread id.")),
			"folder":     enumProp("Where the threads go.", models.FolderArchive, models.FolderTrash, models.FolderInbox),
		}, "thread_ids", "folder"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.moveThreads,
	})

	r.Register(Tool{
		Name:            "list_scheduled_sends",
		Description:     "List the workspace's queued (not-yet-sent) outbound messages, with their task ids.",
		InputSchema:     objectSchema(map[string]any{}),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermReadUnibox,
		Handler:         d.listScheduledSends,
	})

	r.Register(Tool{
		Name:        "cancel_scheduled_send",
		Description: "Cancel a queued outbound message before it sends.",
		InputSchema: objectSchema(map[string]any{
			"task_id": strProp("The scheduled send's task id (from list_scheduled_sends)."),
		}, "task_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.cancelScheduledSend,
	})
}

func (d Deps) markThreadSeen(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadID string `json:"thread_id"`
		Seen     *bool  `json:"seen"`
	}](args)
	if err != nil {
		return "", err
	}
	if in.ThreadID == "" {
		return "", ErrInvalidArgs
	}
	res, xerr := d.Unibox.GetByThread(ctx, inv.OrgID, uuid.Nil, in.ThreadID, "100", "")
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	ids := make([]uuid.UUID, 0, len(res.Data))
	for _, m := range res.Data {
		if m.ID != uuid.Nil {
			ids = append(ids, m.ID)
		}
	}
	if len(ids) == 0 {
		return jsonResult(map[string]any{"ok": true, "updated": 0})
	}
	seen := true
	if in.Seen != nil {
		seen = *in.Seen
	}
	// By thread, so unseen follows the same rule as the inbox's Mark as unread.
	if _, xerr := d.Unibox.MarkSeenBulk(ctx, inv.OrgID, &models.MarkSeen{ThreadIDs: []string{in.ThreadID}, Seen: seen}); xerr != nil {
		return "", fromErrx(xerr)
	}
	return jsonResult(map[string]any{"ok": true, "updated": len(ids), "seen": seen})
}

// moveThreads files conversations the way PATCH /unibox/folder does, audited so teammates' lists follow.
func (d Deps) moveThreads(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadIDs []string `json:"thread_ids"`
		Folder    string   `json:"folder"`
	}](args)
	if err != nil {
		return "", err
	}
	ids := make([]string, 0, len(in.ThreadIDs))
	for _, id := range in.ThreadIDs {
		if id = strings.TrimSpace(id); id != "" {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return "", ErrInvalidArgs
	}
	data := &models.MoveFolder{ThreadIDs: ids, Folder: in.Folder}
	if _, xerr := d.Unibox.MoveFolderBulk(ctx, inv.OrgID, data); xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityUnibox, nil, map[string]string{
		"action":   "move_folder",
		"folder":   in.Folder,
		"messages": "0",
		"threads":  strconv.Itoa(len(ids)),
	})
	return jsonResult(map[string]any{"ok": true, "folder": in.Folder, "threads": len(ids)})
}

func (d Deps) setThreadLabels(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadID    string   `json:"thread_id"`
		CategoryIDs []string `json:"category_ids"`
	}](args)
	if err != nil {
		return "", err
	}
	if in.ThreadID == "" || in.CategoryIDs == nil {
		return "", ErrInvalidArgs
	}
	catIDs := make([]uuid.UUID, 0, len(in.CategoryIDs))
	for _, c := range in.CategoryIDs {
		id, perr := parseUUIDArg(c)
		if perr != nil {
			return "", perr
		}
		catIDs = append(catIDs, id)
	}
	labels, xerr := d.Unibox.SetThreadLabels(ctx, inv.OrgID, inv.UserID, in.ThreadID, catIDs)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityUnibox, nil, nil)
	return jsonResult(map[string]any{"ok": true, "labels": labels})
}

func (d Deps) snoozeThread(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadID     string `json:"thread_id"`
		SnoozedUntil string `json:"snoozed_until"`
	}](args)
	if err != nil {
		return "", err
	}
	if in.ThreadID == "" {
		return "", ErrInvalidArgs
	}
	until, perr := time.Parse(time.RFC3339, in.SnoozedUntil)
	if perr != nil {
		return "", ErrInvalidArgs
	}
	snooze, xerr := d.Unibox.Snooze(ctx, inv.OrgID, inv.UserID, []string{in.ThreadID}, until)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityUnibox, nil, nil)
	return jsonResult(snooze)
}

func (d Deps) unsnoozeThread(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadID string `json:"thread_id"`
	}](args)
	if err != nil {
		return "", err
	}
	if in.ThreadID == "" {
		return "", ErrInvalidArgs
	}
	if xerr := d.Unibox.Unsnooze(ctx, inv.OrgID, inv.UserID, []string{in.ThreadID}); xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityUnibox, nil, nil)
	return jsonResult(map[string]any{"ok": true, "thread_id": in.ThreadID})
}

func (d Deps) listScheduledSends(ctx context.Context, inv Invocation, _ json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	items, xerr := d.Unibox.ListScheduled(ctx, inv.OrgID, nil)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	return jsonResult(map[string]any{"scheduled": items, "count": len(items)})
}

func (d Deps) cancelScheduledSend(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		TaskID string `json:"task_id"`
	}](args)
	if err != nil {
		return "", err
	}
	tid, err := parseUUIDArg(in.TaskID)
	if err != nil {
		return "", err
	}
	if xerr := d.Unibox.CancelScheduled(ctx, inv.OrgID, tid, nil); xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityUnibox, &tid, nil)
	return jsonResult(map[string]any{"ok": true, "task_id": tid.String()})
}
