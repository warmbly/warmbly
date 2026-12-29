package cipher

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"io"
)

func (c *Cipher) Encrypt(ctx context.Context, s string) (string, error) {
	if s == "" {
		return "", nil // handle empty string
	}
	data, err := c.SealBytes([]byte(s), nil)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(data), nil
}

// SealBytes binds a binary payload to its record without a text encoding.
func (c *Cipher) SealBytes(plain, scope []byte) ([]byte, error) {
	block, err := aes.NewCipher(c.plainDEK)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, err
	}
	return gcm.Seal(nonce, nonce, plain, scope), nil
}
