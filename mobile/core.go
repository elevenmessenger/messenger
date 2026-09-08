// Package core is the native client boundary. Only strings, bytes, integers and
// listener interfaces cross gomobile; secrets never cross the network boundary.
package core

import (
	"errors"
	"lchat/internal/e2ee"
)

func Seal(key, plaintext []byte) ([]byte, error) {
	if len(key) != 32 {
		return nil, errors.New("invalid key")
	}
	return e2ee.EncryptBytes(key, plaintext)
}
func Open(key, ciphertext []byte) ([]byte, error) {
	if len(key) != 32 {
		return nil, errors.New("invalid key")
	}
	return e2ee.DecryptBytes(key, ciphertext)
}
func Unwrap(wrapped, privateKey string) ([]byte, error) {
	raw, err := e2ee.UnwrapThreadKey(wrapped, privateKey)
	if err != nil {
		return nil, errors.New("cannot unwrap key")
	}
	return e2ee.ImportKey(raw)
}
