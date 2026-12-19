package wmail

import (
	"bytes"
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
)

func (c *WMail) StoreBody(ctx context.Context, emailMessageID uuid.UUID, data *emsg.EmailBlob) error {
	if c.Storage == nil {
		return errors.New("mailbox body storage unavailable")
	}
	bytedata, err := data.EncodeBinary()
	if err != nil {
		return err
	}

	key := config.StorageEndpointEmailBody(c.UserID, c.ID, emailMessageID)

	return c.Storage.Put(ctx, key, bytes.NewReader(bytedata), "")
}

// storeFiles puts the files read with a message into object storage, sealed
// like its body. One that cannot be stored stays listed as left in the mailbox.
func (c *WMail) storeFiles(ctx context.Context, messageID uuid.UUID, files []models.ReceivedFile) []models.ReceivedFile {
	for i := range files {
		if len(files[i].Content) == 0 {
			continue
		}
		if err := c.storeFile(ctx, messageID, files[i]); err != nil {
			log.Warn().Err(err).Str("email_id", c.ID.String()).Msg("sync: attached file not stored; listing it without its content")
			continue
		}
		files[i].Available = true
	}
	return files
}

// keepFiles is how many bytes of files to keep for a message in folder. The
// mailbox's own mail only has its files listed: a campaign sends the same one many times.
func keepFiles(folder string) int64 {
	if folder == models.FolderSent || folder == models.FolderDrafts {
		return 0
	}
	return config.MailboxAttachmentsMaxBytes()
}

// readFiles fills in the files of a message that fit in what it may keep,
// through the provider's own read. One that cannot be read stays listed without its content.
func (c *WMail) readFiles(ctx context.Context, msg *models.EmailMessageData, read func(file models.ReceivedFile, limit int64) ([]byte, error)) {
	budget := keepFiles(msg.Folder)
	for i := range msg.Files {
		file := &msg.Files[i]
		if file.Content == nil && file.ProviderID != "" && file.Size > 0 && file.Size <= budget && ctx.Err() == nil {
			content, err := read(*file, budget)
			if err != nil {
				log.Warn().Err(err).Str("email_id", c.ID.String()).Msg("sync: attached file could not be read; listing it without its content")
				content = nil
			}
			file.Content = content
		}
		if size := int64(len(file.Content)); size == 0 || size > budget {
			file.Content = nil
		} else {
			file.Size, budget = size, budget-size
		}
	}
}

func (c *WMail) storeFile(ctx context.Context, messageID uuid.UUID, file models.ReceivedFile) error {
	if c.Storage == nil || c.CipherService == nil || c.OrgID == nil {
		return errors.New("attached file storage unavailable")
	}
	key, err := c.CipherService.Cipher(ctx, *c.OrgID)
	if err != nil {
		return err
	}
	sealed, err := key.SealBytes(file.Content, emsg.FileScope(c.ID, messageID, file.ID))
	if err != nil {
		return err
	}
	return c.Storage.Put(ctx, config.StorageEndpointReceivedFile(c.UserID, c.ID, messageID, file.ID), bytes.NewReader(sealed), "")
}
