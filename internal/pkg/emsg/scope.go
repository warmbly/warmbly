package emsg

import (
	"crypto/sha256"
	"fmt"
	"strings"

	"github.com/google/uuid"
)

const dispatchPrefix = "pg-emsg/v1/"

// DispatchKey pins the queued command to one ciphertext without disclosing its nonce.
func DispatchKey(payload []byte) string {
	return fmt.Sprintf("%s%x", dispatchPrefix, sha256.Sum256(payload))
}

func IsDispatchKey(key string) bool { return strings.HasPrefix(key, dispatchPrefix) }

func DispatchScope(task, mailbox, worker uuid.UUID) []byte {
	return []byte(fmt.Sprintf("dispatch/v1/%s/%s/%s", task, mailbox, worker))
}

func MailboxScope(mailbox, message uuid.UUID) []byte {
	return []byte(fmt.Sprintf("mailbox/v1/%s/%s", mailbox, message))
}

func FileScope(mailbox, message uuid.UUID, file string) []byte {
	return []byte(fmt.Sprintf("file/v1/%s/%s/%s", mailbox, message, file))
}
