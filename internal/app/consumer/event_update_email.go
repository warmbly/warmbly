package jobs

import (
	"context"
	"errors"
	"fmt"
	"slices"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// staleSyncUpdate is an update older than the stored message: the same folder and UIDVALIDITY, and a lower MODSEQ.
func staleSyncUpdate(stored *models.EmailMessageStoreData, e *models.JobEventEmailUpdate) bool {
	return e.ModSeq != 0 && e.FolderPath != "" && stored.FolderPath == e.FolderPath && stored.Mailbox == e.Mailbox && e.ModSeq < stored.ModSeq
}

func (s *JobsService) HandleUpdateEmail(ctx context.Context, e *models.JobEventEmailUpdate) error {
	email, err := s.emailForSyncUpdate(ctx, e.UserID, e.EmailID, e.ID, func(message *models.EmailMessageStoreData) {
		if staleSyncUpdate(message, e) {
			return
		}
		token := warmupTokenFromMessage(message)
		message.Flags = append([]string{}, e.Flags...)
		if token != "" {
			message.Flags = append(message.Flags, config.WarmupVerifyHeader+":"+token)
		}
		message.UID, message.Mailbox, message.ModSeq = e.UID, e.Mailbox, e.ModSeq
		message.Seen = models.SeenFromFlags(e.Flags)
		if e.FolderPath != "" {
			message.FolderPath = e.FolderPath
		}
		if e.Folder != "" {
			message.Folder = models.NormalizeFolder(e.Folder, e.Flags)
		}
	})
	if err != nil {
		CaptureError(e.UserID, e.EmailID, fmt.Errorf("Email (%s): %w", e.ID.String(), err))
		return err
	}
	if email == nil || staleSyncUpdate(email, e) {
		return nil
	}

	var updateData repository.UpdateUniboxEntry

	if !slices.Equal(email.Flags, e.Flags) {
		updateData.Flags = e.Flags
	}
	// The scan carries the message's whole flag set, so read state follows the
	// provider: mail read in the customer's own client is read here too.
	if seen := models.SeenFromFlags(e.Flags); seen != email.Seen {
		updateData.Seen = &seen
		s.noteOwnerActivity(ctx, e.EmailID, email.InternalDate)
	}
	if email.UID != e.UID {
		updateData.UID = &e.UID
	}
	if email.Mailbox != e.Mailbox {
		updateData.Mailbox = &e.Mailbox
	}
	if email.ModSeq != e.ModSeq {
		updateData.ModSeq = &e.ModSeq
	}
	// The source folder's name, which is its identity. Empty on events from
	// workers predating the field, which keeps the stored value.
	if e.FolderPath != "" && email.FolderPath != e.FolderPath {
		updateData.FolderPath = &e.FolderPath
	}
	// The store follows the provider only when the provider itself moved the
	// message; a scan that keeps naming the same folder leaves local filing be.
	folder, provider, providerMoved := models.ResolveFolderSync(email.Folder, email.ProviderFolder, e.Folder)
	if providerMoved {
		updateData.ProviderFolder = &provider
		if folder != email.Folder {
			updateData.Folder = &folder
		}
	}

	// A report that matches the stored row changes nothing, so it is not announced: a sync pass can relay the same state again.
	changed := !slices.Equal(email.Flags, e.Flags) || updateData.Seen != nil || updateData.UID != nil || updateData.Mailbox != nil || updateData.ModSeq != nil || updateData.FolderPath != nil || providerMoved

	if err := s.UniboxRepository.UpdateEntry(ctx, e.UserID, e.EmailID, e.ID, &updateData); err != nil {
		return err
	}
	if !changed {
		return nil
	}

	email.Flags = e.Flags
	email.Seen = models.SeenFromFlags(e.Flags)
	email.UID = e.UID
	email.Mailbox = e.Mailbox
	email.ModSeq = e.ModSeq
	if providerMoved {
		email.Folder = folder
		email.ProviderFolder = provider
	}
	s.publishEmailUpdated(ctx, e.UserID, email)
	return nil
}

// HandleFolderUpdate files a message where the provider moved it. Like a full
// rescan, it only moves the stored folder when the provider's own placement
// changed, so a message filed in Warmbly stays filed.
func (s *JobsService) HandleFolderUpdate(ctx context.Context, e *models.JobEventFolderUpdate) error {
	if !models.ValidFolder(e.Folder) {
		return nil
	}
	if e.Relayed {
		return s.applyRelayedFolder(ctx, e)
	}
	email, err := s.emailForSyncUpdate(ctx, e.UserID, e.EmailID, e.ID, func(message *models.EmailMessageStoreData) {
		// A pending row is not visible yet, so nothing has filed it locally.
		message.Folder = e.Folder
	})
	if err != nil {
		CaptureError(e.UserID, e.EmailID, fmt.Errorf("Email (%s): %w", e.ID.String(), err))
		return err
	}
	if email == nil {
		return nil
	}

	folder, provider, providerMoved := models.ResolveFolderSync(email.Folder, email.ProviderFolder, e.Folder)
	if !providerMoved {
		return nil
	}
	update := repository.UpdateUniboxEntry{ProviderFolder: &provider}
	if folder != email.Folder {
		update.Folder = &folder
	}
	if err := s.UniboxRepository.UpdateEntry(ctx, e.UserID, e.EmailID, e.ID, &update); err != nil {
		return err
	}

	email.Folder = folder
	email.ProviderFolder = provider
	s.publishEmailUpdated(ctx, e.UserID, email)
	return nil
}

// applyRelayedFolder records where a unibox filing left the message at the
// provider, and never the folder: the filing may have been undone meanwhile.
// UpdateEntry on a missing row is already a no-op.
func (s *JobsService) applyRelayedFolder(ctx context.Context, e *models.JobEventFolderUpdate) error {
	provider := e.Folder
	if provider == models.FolderArchive {
		// Gmail reports an archived message that keeps its SENT label as sent, not archived.
		// Only IMAP rows have a UID, and there SENT is a keyword that says nothing about the folder.
		email, err := s.UniboxRepository.GetForSync(ctx, e.UserID, e.EmailID, e.ID)
		if err != nil && !errors.Is(err, repository.ErrEmailNotFound) {
			return err
		}
		if err == nil && email.UID == 0 && slices.Contains(email.Flags, models.FlagSent) {
			provider = models.FolderSent
		}
	}
	update := repository.UpdateUniboxEntry{ProviderFolder: &provider}
	if e.ProviderID != "" {
		update.ProviderID = &e.ProviderID
	}
	if e.FolderPath != "" && e.UID != 0 && e.Mailbox != 0 {
		// The stored MODSEQ belongs to the folder the message left, so it is cleared with the move.
		var modSeq uint64
		update.FolderPath, update.UID, update.Mailbox, update.ModSeq = &e.FolderPath, &e.UID, &e.Mailbox, &modSeq
	}
	return s.UniboxRepository.UpdateEntry(ctx, e.UserID, e.EmailID, e.ID, &update)
}

// emailForSyncUpdate rechecks visible mail if verification won the pending-row lock.
var ErrSyncArrivalPending = errors.New("sync arrival pending delivery")

type syncArrivalPendingError struct {
	user, email, id uuid.UUID
}

func (e *syncArrivalPendingError) Error() string { return ErrSyncArrivalPending.Error() }
func (e *syncArrivalPendingError) Unwrap() error { return ErrSyncArrivalPending }

func (s *JobsService) emailForSyncUpdate(ctx context.Context, userID, emailID, id uuid.UUID, updatePending func(*models.EmailMessageStoreData)) (*models.EmailMessageStoreData, error) {
	message, err := s.UniboxRepository.GetForSync(ctx, userID, emailID, id)
	if !errors.Is(err, repository.ErrEmailNotFound) {
		return message, err
	}
	updated, err := s.UniboxRepository.UpdatePendingEmail(ctx, userID, id, func(message *models.EmailMessageStoreData) {
		if message.EmailID == emailID {
			updatePending(message)
		}
	})
	if err != nil || updated {
		return nil, err
	}
	message, err = s.UniboxRepository.GetForSync(ctx, userID, emailID, id)
	if errors.Is(err, repository.ErrEmailNotFound) && s.ArrivalOutbox != nil {
		pending, lookupErr := s.ArrivalOutbox.HasPendingArrival(ctx, userID, emailID, id)
		if lookupErr != nil {
			return nil, lookupErr
		}
		if pending {
			return nil, &syncArrivalPendingError{user: userID, email: emailID, id: id}
		}
		// Delivery may have finished between the visible-row read and the marker read.
		message, err = s.UniboxRepository.GetForSync(ctx, userID, emailID, id)
	}
	if errors.Is(err, repository.ErrEmailNotFound) {
		return nil, nil
	}
	return message, err
}
