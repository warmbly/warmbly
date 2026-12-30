package wmail

import (
	"time"

	"github.com/warmbly/warmbly/internal/client/msgraph"
	"github.com/warmbly/warmbly/internal/models"
)

// importEndCursor records how the import ended, beside the folder cursors: not
// done when the message limit stopped it, done when it reached the end of its window.
const importEndCursor = "warmbly:import-end"

// widerWindowSlack keeps a rounding difference from reading as a longer window.
const widerWindowSlack = time.Hour

// resumeBackfill reopens a complete import when the limits now allow more than
// it took: a higher message limit continues one that limit stopped, a longer
// window reaches further back. An import with no trace of this provider was
// made through another one, whose message ids differ, and is left alone.
func (w *WMail) resumeBackfill(policy models.SyncPolicy) {
	t := w.tracker
	st := &t.state
	if st.BackfillStatus != models.SyncBackfillComplete || st.BackfillSynced >= policy.BackfillMessages {
		return
	}
	end, ended := st.BackfillCursor.Folders[importEndCursor]
	keys := w.importCursors()
	paged := w.EmailType == models.InboxProviderGoogle && st.BackfillCursor.PageToken != ""
	if !ended && !paged && len(keys) == 0 {
		return
	}

	stopped := ended && !end.Done
	if !ended {
		// Older workers left no end marker. They stopped exactly on the limit, a round number.
		stopped = paged || st.BackfillSynced > 0 && st.BackfillSynced%50 == 0
		for _, key := range keys {
			stopped = stopped || !t.folder(key).Done
		}
	}
	wider := false
	if st.BackfillSince != nil && st.BackfillStartedAt != nil {
		since := st.BackfillStartedAt.AddDate(0, 0, -policy.BackfillDays)
		if since.Add(widerWindowSlack).Before(*st.BackfillSince) {
			wider = true
			st.BackfillSince = &since
			st.BackfillCursor.PageToken = ""
		}
	}
	if !stopped && !wider {
		return
	}

	// A folder listed again skips what is already stored.
	for _, key := range keys {
		cur := t.folder(key)
		// A generation walk passes over what the limit refused, and an old Graph link may have lapsed.
		if wider || imapRecoveryCursor(cur) != nil || !cur.Done && cur.Next != "" {
			t.setFolder(key, models.SyncFolderCursor{})
		}
	}
	delete(st.BackfillCursor.Folders, importEndCursor)
	st.BackfillStatus = models.SyncBackfillRunning
	st.BackfillCompletedAt = nil
	t.dirty = true
}

// importCursors are the folders whose cursors the import itself wrote. A folder
// recovered after the import finished has its own window and count.
func (w *WMail) importCursors() []string {
	var folders []string
	switch w.EmailType {
	case models.InboxProviderOutlook:
		folders = msgraph.BackfillFolders
	case models.InboxProviderSMTPIMAP:
		if w.SmtpImapData == nil {
			return nil
		}
		for _, box := range w.SmtpImapData.Mailboxes {
			if imapBackfillEligible(box) {
				folders = append(folders, box.Name)
			}
		}
	}
	var keys []string
	for _, name := range folders {
		cur, ok := w.tracker.state.BackfillCursor.Folders[name]
		if !ok {
			continue
		}
		if recovery := imapRecoveryCursor(cur); recovery != nil && !recovery.Initial {
			continue
		}
		keys = append(keys, name)
	}
	return keys
}
