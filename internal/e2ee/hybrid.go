package e2ee

// 🤖 The hybrid (post-quantum) key wrap — crypto.js's "post-quantum hybrid
// wrap" section, byte for byte (docs/pq-key-wrap.md):
//
//	0x02 || ephPub(65) || kemCt(1568) || iv(12) || ciphertext+tag
//
//	key = HKDF-SHA256(ikm = kemSecret || ecdhSecret || ephPub || recipientEcPub,
//	                  salt = "", info = "lchat-hybrid-wrap-v2")
//	AAD = the 1634-byte header (version, ephPub, kemCt)
//
// Opening a blob needs both the member's P-256 private key and their ML-KEM-1024
// key, so a future break of elliptic curves alone doesn't open stored wraps.
// The ML-KEM private key is the 64-byte FIPS 203 seed, the form crypto/mlkem,
// noble (web) and CryptoKit share.

import (
	"crypto/ecdh"
	"crypto/mlkem"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
)

const (
	hybridV2        = 0x02
	hybridInfo      = "lchat-hybrid-wrap-v2"
	hybridHeaderLen = 1 + 65 + mlkem.CiphertextSize1024
)

// ErrNoPQKey is returned for a hybrid blob when no ML-KEM key was supplied —
// the reader hasn't been given its post-quantum key yet.
var ErrNoPQKey = errors.New("e2ee: hybrid wrap needs a post-quantum key")

// PQKeypair is an ML-KEM-1024 keypair as crypto.js generatePqKeypair returns
// it: base64url encapsulation key (1568 bytes) and seed (64 bytes).
type PQKeypair struct {
	PublicKey  string
	PrivateKey string
}

// GeneratePQKeypair mirrors crypto.js generatePqKeypair.
func GeneratePQKeypair() (PQKeypair, error) {
	dk, err := mlkem.GenerateKey1024()
	if err != nil {
		return PQKeypair{}, err
	}
	return PQKeypair{
		PublicKey:  B64uEncode(dk.EncapsulationKey().Bytes()),
		PrivateKey: B64uEncode(dk.Bytes()),
	}, nil
}

// PQPublicFromPrivate mirrors crypto.js pqPublicFromPrivate.
func PQPublicFromPrivate(pqPrivB64 string) (string, error) {
	dk, err := parsePQPriv(pqPrivB64)
	if err != nil {
		return "", err
	}
	return B64uEncode(dk.EncapsulationKey().Bytes()), nil
}

func parsePQPriv(pqPrivB64 string) (*mlkem.DecapsulationKey1024, error) {
	seed, err := B64uDecode(pqPrivB64)
	if err != nil {
		return nil, err
	}
	return mlkem.NewDecapsulationKey1024(seed)
}

func hybridKey(kemSecret, ecdhSecret, ephPub, recipientPub []byte) ([]byte, error) {
	ikm := make([]byte, 0, 32+32+65+65)
	ikm = append(ikm, kemSecret...)
	ikm = append(ikm, ecdhSecret...)
	ikm = append(ikm, ephPub...)
	ikm = append(ikm, recipientPub...)
	return hkdfBits(ikm, hybridInfo, 32)
}

func sealHybrid(recipientPubB64, recipientPQPubB64 string, pt []byte) (string, error) {
	recipient, err := parsePub(recipientPubB64)
	if err != nil {
		return "", err
	}
	ekRaw, err := B64uDecode(recipientPQPubB64)
	if err != nil {
		return "", err
	}
	ek, err := mlkem.NewEncapsulationKey1024(ekRaw)
	if err != nil {
		return "", err
	}
	eph, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	ecdhSecret, err := eph.ECDH(recipient)
	if err != nil {
		return "", err
	}
	kemSecret, kemCt := ek.Encapsulate()
	ephPub := eph.PublicKey().Bytes()
	header := make([]byte, 0, hybridHeaderLen)
	header = append(header, hybridV2)
	header = append(header, ephPub...)
	header = append(header, kemCt...)
	key, err := hybridKey(kemSecret, ecdhSecret, ephPub, recipient.Bytes())
	if err != nil {
		return "", err
	}
	gcm, err := newGCM(key)
	if err != nil {
		return "", err
	}
	iv := make([]byte, 12)
	if _, err := rand.Read(iv); err != nil {
		return "", err
	}
	out := append(append(header, iv...), gcm.Seal(nil, iv, pt, header)...)
	return B64uEncode(out), nil
}

func openHybrid(buf []byte, privKeyB64, pqPrivB64 string) ([]byte, error) {
	if pqPrivB64 == "" {
		return nil, ErrNoPQKey
	}
	if len(buf) < hybridHeaderLen+12+16 {
		return nil, fmt.Errorf("e2ee: hybrid blob too short")
	}
	header := buf[:hybridHeaderLen]
	ephPubRaw := header[1:66]
	kemCt := header[66:]
	priv, err := parsePriv(privKeyB64)
	if err != nil {
		return nil, err
	}
	dk, err := parsePQPriv(pqPrivB64)
	if err != nil {
		return nil, err
	}
	ephPub, err := ecdh.P256().NewPublicKey(ephPubRaw)
	if err != nil {
		return nil, err
	}
	ecdhSecret, err := priv.ECDH(ephPub)
	if err != nil {
		return nil, err
	}
	kemSecret, err := dk.Decapsulate(kemCt)
	if err != nil {
		return nil, err
	}
	key, err := hybridKey(kemSecret, ecdhSecret, ephPubRaw, priv.PublicKey().Bytes())
	if err != nil {
		return nil, err
	}
	gcm, err := newGCM(key)
	if err != nil {
		return nil, err
	}
	iv := buf[hybridHeaderLen : hybridHeaderLen+12]
	return gcm.Open(nil, iv, buf[hybridHeaderLen+12:], header)
}

// WrapThreadKeyHybrid mirrors crypto.js wrapThreadKeyHybrid.
func WrapThreadKeyHybrid(threadKeyB64, recipientPubB64, recipientPQPubB64 string) (string, error) {
	raw, err := B64uDecode(threadKeyB64)
	if err != nil {
		return "", err
	}
	return sealHybrid(recipientPubB64, recipientPQPubB64, raw)
}

// SealForPubHybrid mirrors crypto.js sealForPubHybrid.
func SealForPubHybrid(recipientPubB64, recipientPQPubB64 string, v any) (string, error) {
	pt, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	return sealHybrid(recipientPubB64, recipientPQPubB64, pt)
}
