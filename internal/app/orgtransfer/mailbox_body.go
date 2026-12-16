package orgtransfer

import (
	"encoding/json"
	"errors"
	"slices"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
)

func (m *Manifest) checkMailboxBodyImport(groups []models.OrgDataGroup, unlocked bool) error {
	if !unlocked || !slices.Contains(groups, models.OrgDataGroupInbox) || config.PostgresMessageBodies() {
		return nil
	}
	for _, table := range m.Tables {
		if table.Name == mailboxBodiesTable && table.Rows > 0 {
			return errors.New("To restore original inbox messages, enable Postgres message storage on the destination after upgrading all readers. You can also leave Inbox out of the import.")
		}
	}
	return nil
}

func mailboxBodyScope(row map[string]json.RawMessage, key *cipher.Cipher) ([]byte, error) {
	mailbox, merr := uuid.Parse(jsonString(row["email_id"]))
	message, ierr := uuid.Parse(jsonString(row["id"]))
	if merr != nil || ierr != nil || mailbox == uuid.Nil || message == uuid.Nil || key == nil {
		return nil, errors.New("mailbox body identity or organization key unavailable")
	}
	return emsg.MailboxScope(mailbox, message), nil
}

func exportMailboxBody(row map[string]json.RawMessage, key *cipher.Cipher, archiveKey []byte) ([]byte, error) {
	scope, err := mailboxBodyScope(row, key)
	if err != nil {
		return nil, err
	}
	stored, err := decodeBytea(jsonString(row["payload"]))
	if err != nil {
		return nil, err
	}
	data, err := key.OpenBytes([]byte(stored), scope)
	if err != nil {
		return nil, err
	}
	sealed, err := sealScopedValue(archiveKey, data, scope)
	if err != nil {
		return nil, err
	}
	row["payload"], err = json.Marshal(sealed)
	if err != nil {
		return nil, err
	}
	return json.Marshal(row)
}

func importMailboxBody(row map[string]json.RawMessage, key *cipher.Cipher, archiveKey []byte) ([]byte, error) {
	// Allow two text parts and their archive encoding before allocating the decoded envelope.
	if len(row["payload"]) > 4*config.MaxEmailBodySize {
		return nil, errors.New("mailbox body exceeds the archive size limit")
	}
	scope, err := mailboxBodyScope(row, key)
	if err != nil {
		return nil, err
	}
	raw, err := openScopedValue(archiveKey, jsonString(row["payload"]), scope)
	if err != nil {
		return nil, err
	}
	if err := emsg.ValidateMailboxBody([]byte(raw), config.MaxEmailBodySize); err != nil {
		return nil, err
	}
	sealed, err := key.SealBytes([]byte(raw), scope)
	if err != nil {
		return nil, err
	}
	row["payload"], err = json.Marshal(encodeBytea(string(sealed)))
	if err != nil {
		return nil, err
	}
	return json.Marshal(row)
}
