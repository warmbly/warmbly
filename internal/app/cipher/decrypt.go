package cipher

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"errors"
)

// ErrDecrypt is the one error Decrypt returns, whatever was wrong with the
// input: malformed, short, tampered or sealed under another key.
var ErrDecrypt = errors.New("cipher: value could not be decrypted")

func (c *Cipher) Decrypt(ctxc context.Context, s string) (string, error) {
	encSecret, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return "", ErrDecrypt
	}
	data, err := c.OpenBytes(encSecret, nil)
	return string(data), err
}

// OpenBytes authenticates the record identity together with its bytes.
func (c *Cipher) OpenBytes(encSecret, scope []byte) ([]byte, error) {
	block, err := aes.NewCipher(c.plainDEK)
	if err != nil {
		return nil, ErrDecrypt
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, ErrDecrypt
	}
	nonceSize := gcm.NonceSize()
	if len(encSecret) < nonceSize+gcm.Overhead() {
		return nil, ErrDecrypt
	}
	nonce, ciphertext := encSecret[:nonceSize], encSecret[nonceSize:]
	plaintext, err := gcm.Open(nil, nonce, ciphertext, scope)
	if err != nil {
		return nil, ErrDecrypt
	}
	return plaintext, nil
}
