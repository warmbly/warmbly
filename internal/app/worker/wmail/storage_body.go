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
