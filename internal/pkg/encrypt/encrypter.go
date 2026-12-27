package encrypt

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"os"

	"github.com/warmbly/warmbly/internal/pkg/secretset"
)

// Encrypted holds the hex-encoded ciphertext and nonce.
// It is JSON-marshalable and can be stored in PostgreSQL (JSONB) or Redis.
type Encrypted struct {
	Ciphertext string `json:"ct" db:"ciphertext"` // hex
	Nonce      string `json:"n" db:"nonce"`       // hex
}

// ErrUnreadable is a value shaped like ciphertext that no configured key opens.
var ErrUnreadable = errors.New("sealed value does not open under any configured credential key")

// ErrDecrypt is the one error a decrypt returns, whatever was wrong with the input.
var ErrDecrypt = errors.New("encrypt: value could not be decrypted")

// Encrypter performs AES-GCM encryption with a fixed 32-byte key.
type Encrypter struct {
	aead     cipher.AEAD
	readKeys []cipher.AEAD
}

// FromEnv creates an Encrypter from the CREDENTIALS_ENCRYPTION_KEY env var
// (64 hex chars = 32 bytes). Returns (nil, nil) when the var is unset so
// callers can keep booting without credential sealing configured.
func FromEnv() (*Encrypter, error) {
	keys, err := secretset.Parse(os.Getenv("CREDENTIALS_ENCRYPTION_READ_KEYS"))
	if err != nil {
		return nil, err
	}
	key := os.Getenv("CREDENTIALS_ENCRYPTION_KEY")
	if key == "" {
		if len(keys) > 0 {
			return nil, errors.New("credential read keys require a primary encryption key")
		}
		return nil, nil
	}
	primary, err := NewEncrypterFromHex(key)
	if err != nil {
		return nil, err
	}
	for _, value := range keys {
		if value == key {
			continue
		}
		reader, err := NewEncrypterFromHex(value)
		if err != nil {
			return nil, errors.New("invalid additional credential read key")
		}
		primary.readKeys = append(primary.readKeys, reader.aead)
	}
	return primary, nil
}

// NewEncrypterFromHex creates an Encrypter from a 64-character hex key.
func NewEncrypterFromHex(hexKey string) (*Encrypter, error) {
	// A decoding error quotes the offending byte, which is key material.
	key, err := hex.DecodeString(hexKey)
	if err != nil || len(key) != 32 {
		return nil, errors.New("key must be 32 bytes (64 hex chars)")
	}
	return NewEncrypter(key)
}

// NewEncrypter creates an Encrypter from a raw 32-byte key.
func NewEncrypter(key []byte) (*Encrypter, error) {
	if len(key) != 32 {
		return nil, errors.New("key must be 32 bytes")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return &Encrypter{aead: aead}, nil
}

// Encrypt returns a hex-encoded ciphertext that contains the nonce prefix.
func (e *Encrypter) Encrypt(plaintext string) (string, error) {
	enc, err := e.EncryptBytes([]byte(plaintext))
	if err != nil {
		return "", err
	}
	return enc.Hex(), nil
}

// Decrypt accepts the hex string produced by Encrypt.
func (e *Encrypter) Decrypt(hexStr string) (string, error) {
	enc, err := ParseHex(hexStr)
	if err != nil {
		return "", ErrDecrypt
	}
	plain, err := e.DecryptEncrypted(enc)
	if err != nil {
		return "", ErrDecrypt
	}
	return string(plain), nil
}

// ---------------------------------------------------------------------
// Low-level byte-oriented API (preferred for services/repositories)
// ---------------------------------------------------------------------

// EncryptBytes encrypts a byte slice and returns a structured Encrypted.
func (e *Encrypter) EncryptBytes(plain []byte) (*Encrypted, error) {
	sealed, err := e.SealBytes(plain, nil)
	if err != nil {
		return nil, err
	}
	n := e.aead.NonceSize()
	return &Encrypted{
		Ciphertext: hex.EncodeToString(sealed[n:]),
		Nonce:      hex.EncodeToString(sealed[:n]),
	}, nil
}

// DecryptEncrypted decrypts a structured Encrypted value.
func (e *Encrypter) DecryptEncrypted(enc *Encrypted) ([]byte, error) {
	nonce, err := hex.DecodeString(enc.Nonce)
	if err != nil || len(nonce) != e.aead.NonceSize() {
		return nil, ErrDecrypt
	}
	ct, err := hex.DecodeString(enc.Ciphertext)
	if err != nil {
		return nil, ErrDecrypt
	}
	return e.OpenBytes(append(nonce, ct...), nil)
}

// SealBytes returns nonce and ciphertext under the primary key, authenticated together with scope.
func (e *Encrypter) SealBytes(plain, scope []byte) ([]byte, error) {
	nonce := make([]byte, e.aead.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, err
	}
	return e.aead.Seal(nonce, nonce, plain, scope), nil
}

// OpenBytes opens what SealBytes produced for the same scope, under the primary key or any read key.
func (e *Encrypter) OpenBytes(sealed, scope []byte) ([]byte, error) {
	plain, _, err := e.openBytes(sealed, scope)
	return plain, err
}

// openBytes also reports whether the primary key was the one that opened the value.
func (e *Encrypter) openBytes(sealed, scope []byte) (plain []byte, primary bool, err error) {
	n := e.aead.NonceSize()
	if len(sealed) < n+e.aead.Overhead() {
		return nil, false, ErrDecrypt
	}
	if plain, err := e.aead.Open(nil, sealed[:n], sealed[n:], scope); err == nil {
		return plain, true, nil
	}
	for _, reader := range e.readKeys {
		if plain, err := reader.Open(nil, sealed[:n], sealed[n:], scope); err == nil {
			return plain, false, nil
		}
	}
	return nil, false, ErrDecrypt
}

// Reseal returns stored sealed under the primary key when only a read key opens it; changed is false when the primary already does.
func (e *Encrypter) Reseal(stored string) (resealed string, changed bool, err error) {
	raw, err := hex.DecodeString(stored)
	if err != nil {
		return "", false, ErrUnreadable
	}
	out, changed, err := e.ResealBytes(raw, nil)
	return hex.EncodeToString(out), changed, err
}

// ResealBytes is Reseal for a value SealBytes produced, keeping its scope.
func (e *Encrypter) ResealBytes(sealed, scope []byte) (resealed []byte, changed bool, err error) {
	plain, primary, err := e.openBytes(sealed, scope)
	if err != nil {
		return nil, false, ErrUnreadable
	}
	if primary {
		return nil, false, nil
	}
	resealed, err = e.SealBytes(plain, scope)
	return resealed, err == nil, err
}

// LooksSealed reports whether stored has the shape Encrypt produces: hex nonce, ciphertext and a full GCM tag.
func LooksSealed(stored string) bool {
	if len(stored)%2 != 0 || len(stored) < 2*(12+16) {
		return false
	}
	_, err := hex.DecodeString(stored)
	return err == nil
}

// ---------------------------------------------------------------------
// Helper for the old "single hex string" format
// ---------------------------------------------------------------------

// Hex returns ciphertext||nonce as a single hex string (same as your original code).
func (e *Encrypted) Hex() string {
	// nonce (12 bytes) + ciphertext
	rawNonce, _ := hex.DecodeString(e.Nonce)
	rawCt, _ := hex.DecodeString(e.Ciphertext)
	return hex.EncodeToString(append(rawNonce, rawCt...))
}

// ParseHex restores an Encrypted from the single-hex format.
func ParseHex(hexStr string) (*Encrypted, error) {
	data, err := hex.DecodeString(hexStr)
	if err != nil {
		return nil, ErrDecrypt
	}
	nonceSize := 12 // GCM standard nonce
	if len(data) < nonceSize {
		return nil, ErrDecrypt
	}
	return &Encrypted{
		Nonce:      hex.EncodeToString(data[:nonceSize]),
		Ciphertext: hex.EncodeToString(data[nonceSize:]),
	}, nil
}
