package e2ee

// 🤖 Rastrillo crypto v2 sealing, the post-quantum format Eleven converges
// on (docs/pq-key-wrap.md). This is a port of the box half of rastrillo's
// crypto/v2.go, crypto/v2_keys.go and crypto/v2_seal.go (amadan.net
// rastrillo/rastrillo, main at e92fa080), byte for byte, and
// testdata/rastrillo-golden-v2.json pins it to rastrillo's vectors. The
// spec is rastrillo's docs/superpowers/specs/2026-12-04-crypto-v2-design.md.
// We copy instead of importing the module so this binary keeps building from
// public sources alone. A change here that the vectors don't force is a fork.
//
//	sealed = 02 (version) ‖ 01 (suite) ‖ enc(1665) ‖ ct
//
// It is standard HPKE (RFC 9180) base mode: KEM MLKEM1024-P384, KDF
// HKDF-SHA256, AEAD AES-256-GCM. One message per context, so no nonce
// travels. The info binds the caller's context and the recipient's key id.
// The AAD binds the tag, enc and the caller's AAD, so an envelope has one
// spelling.
//
// A box key is a 32-byte seed. It is a key of its own: it is not derived
// from, and does not need, the member's P-256 key. Its tagged public key is
// 02 01 ‖ ML-KEM-1024 encapsulation key(1568) ‖ P-384 point(97).
//
// Nothing calls this yet. The interim 0x02 format in hybrid.go is replaced
// once the web twin lands (rastrillo's crypto-v2.mjs).

import (
	"bytes"
	"crypto/hpke"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
)

const (
	versionV2   byte = 0x02
	suiteSealV2 byte = 0x01 // HPKE base, MLKEM1024-P384, HKDF-SHA256, AES-256-GCM

	// SeedLenV2 is a box key's private half: the whole private key.
	SeedLenV2 = 32
	// BoxPublicKeyLenV2 counts the two tag bytes.
	BoxPublicKeyLenV2 = 2 + 1665
	// SealOverheadV2 is what SealV2 adds to a plaintext.
	SealOverheadV2 = 2 + encLenV2 + 16

	encLenV2       = 1665 // ML-KEM-1024 ciphertext (1568) ‖ P-384 point (97)
	maxContextV2   = 255
	maxAADV2       = 1 << 16
	maxPlaintextV2 = 16 << 20

	keyIDLabelV2    = "rastrillo/crypto/v2/key-id\x00"
	sealInfoLabelV2 = "rastrillo/crypto/v2/seal\x00"
	sealAADLabelV2  = "rastrillo/crypto/v2/seal-aad\x00"
)

// ErrUnsupportedV2 is OpenV2's answer to an envelope whose tag is not 02 01:
// "another version or suite", as opposed to "tampered". The tag is read
// before anything is authenticated, so this proves nothing about who wrote it.
var ErrUnsupportedV2 = errors.New("e2ee: unsupported version or suite")

// ErrTooLargeV2 is a plaintext over 16 MiB, or an envelope too long to hold
// one. v2 seals keys and messages; bulk data goes under a sealed key.
var ErrTooLargeV2 = errors.New("e2ee: plaintext is over 16 MiB")

// errOpenV2 is every failure once the tag is known. It is one error so it
// never says which of the key, the context, the AAD or the bytes was wrong.
var errOpenV2 = errors.New("e2ee: cannot open: wrong key, context or AAD, " +
	"or the sealed bytes were changed")

var (
	errContextV2  = errors.New("e2ee: context must be 1 to 255 bytes of printable ASCII with no space")
	errAADV2      = errors.New("e2ee: AAD is over 65,536 bytes")
	errNoBoxKeyV2 = errors.New("e2ee: box key is missing")
)

// BoxKey is an MLKEM1024-P384 key made from a 32-byte seed.
type BoxKey struct {
	private hpke.PrivateKey
	public  []byte
}

// NewBoxKey makes a box key from a fresh random seed.
func NewBoxKey() (*BoxKey, error) {
	seed := make([]byte, SeedLenV2)
	if _, err := rand.Read(seed); err != nil {
		return nil, fmt.Errorf("e2ee: generate seed: %w", err)
	}
	return BoxKeyFromSeed(seed)
}

// BoxKeyFromSeed makes a box key from its 32-byte seed. SHAKE256 of the seed
// gives the ML-KEM-1024 seed and then the P-384 scalar, as crypto/hpke reads
// them.
func BoxKeyFromSeed(seed []byte) (*BoxKey, error) {
	if len(seed) != SeedLenV2 {
		return nil, fmt.Errorf("e2ee: a v2 seed must be %d bytes, got %d", SeedLenV2, len(seed))
	}
	private, err := hpke.MLKEM1024P384().NewPrivateKey(seed)
	if err != nil {
		return nil, fmt.Errorf("e2ee: box key: %w", err)
	}
	public := append([]byte{versionV2, suiteSealV2}, private.PublicKey().Bytes()...)
	return &BoxKey{private: private, public: public}, nil
}

// Seed returns a copy of the 32-byte seed, the whole private key.
func (key *BoxKey) Seed() []byte {
	if !key.whole() {
		return nil
	}
	seed, err := key.private.Bytes()
	if err != nil {
		return nil
	}
	return bytes.Clone(seed)
}

// Public returns the tagged public key, 1,667 bytes.
func (key *BoxKey) Public() []byte {
	if !key.whole() {
		return nil
	}
	return bytes.Clone(key.public)
}

func (key *BoxKey) whole() bool { return key != nil && key.private != nil }

// ValidBoxPublicKeyV2 reports whether public is a tagged v2 box public key
// that can be sealed to: tag, exact length, FIPS 203's modulus check on the
// ML-KEM half and an on-curve uncompressed P-384 point.
func ValidBoxPublicKeyV2(public []byte) bool {
	_, err := boxPublicKeyV2(public)
	return err == nil
}

// BoxKeyIDV2 is SHA-256("rastrillo/crypto/v2/key-id" ‖ 0x00 ‖ public) for a
// valid tagged box public key.
func BoxKeyIDV2(public []byte) ([32]byte, error) {
	if _, err := boxPublicKeyV2(public); err != nil {
		return [32]byte{}, err
	}
	return keyIDV2(public), nil
}

// SealV2 seals plaintext to a tagged box public key. context names what the
// envelope is for (1 to 255 bytes, 0x21 to 0x7e). aad is neither sealed nor
// sent, at most 65,536 bytes, and OpenV2 must be given the same. Anybody can
// seal to a public key, so an envelope says nothing about who made it.
func SealV2(recipientPublic []byte, context string, aad, plaintext []byte) ([]byte, error) {
	if err := checkSealInputsV2(context, aad); err != nil {
		return nil, err
	}
	if len(plaintext) > maxPlaintextV2 {
		return nil, ErrTooLargeV2
	}
	recipient, err := boxPublicKeyV2(recipientPublic)
	if err != nil {
		return nil, err
	}
	enc, sender, err := hpke.NewSender(recipient, hpke.HKDFSHA256(), hpke.AES256GCM(),
		sealInfoV2(context, recipientPublic))
	if err != nil {
		return nil, fmt.Errorf("e2ee: seal: %w", err)
	}
	ciphertext, err := sender.Seal(sealAADV2(enc, aad), plaintext)
	if err != nil {
		return nil, fmt.Errorf("e2ee: seal: %w", err)
	}
	sealed := make([]byte, 0, SealOverheadV2+len(plaintext))
	sealed = append(sealed, versionV2, suiteSealV2)
	sealed = append(sealed, enc...)
	return append(sealed, ciphertext...), nil
}

// OpenV2 opens an envelope SealV2 sealed to key's public key, given the same
// context and aad. It refuses, in order: no key; a malformed context; an aad
// over the limit; under two bytes (errOpenV2); a tag that isn't 02 01
// (ErrUnsupportedV2); too short (errOpenV2) or too long (ErrTooLargeV2);
// then anything else as the one errOpenV2. Rastrillo's open_refused vectors
// pin that order.
func OpenV2(key *BoxKey, context string, aad, sealed []byte) ([]byte, error) {
	if !key.whole() {
		return nil, errNoBoxKeyV2
	}
	if err := checkSealInputsV2(context, aad); err != nil {
		return nil, err
	}
	enc, ciphertext, err := splitSealedV2(sealed)
	if err != nil {
		return nil, err
	}
	// NewRecipient refuses a P-384 half that isn't an uncompressed point on
	// the curve. A changed ML-KEM half gives another secret and fails below.
	recipient, err := hpke.NewRecipient(enc, key.private, hpke.HKDFSHA256(), hpke.AES256GCM(),
		sealInfoV2(context, key.public))
	if err != nil {
		return nil, errOpenV2
	}
	plaintext, err := recipient.Open(sealAADV2(enc, aad), ciphertext)
	if err != nil {
		return nil, errOpenV2
	}
	return plaintext, nil
}

func checkSealInputsV2(context string, aad []byte) error {
	if len(context) < 1 || len(context) > maxContextV2 {
		return errContextV2
	}
	for i := 0; i < len(context); i++ {
		if context[i] < 0x21 || context[i] > 0x7e {
			return errContextV2
		}
	}
	if len(aad) > maxAADV2 {
		return errAADV2
	}
	return nil
}

func splitSealedV2(sealed []byte) (enc, ciphertext []byte, err error) {
	if len(sealed) < 2 {
		return nil, nil, errOpenV2
	}
	if sealed[0] != versionV2 || sealed[1] != suiteSealV2 {
		return nil, nil, ErrUnsupportedV2
	}
	if len(sealed) < SealOverheadV2 {
		return nil, nil, errOpenV2
	}
	if len(sealed) > SealOverheadV2+maxPlaintextV2 {
		return nil, nil, ErrTooLargeV2
	}
	return sealed[2 : 2+encLenV2], sealed[2+encLenV2:], nil
}

func boxPublicKeyV2(public []byte) (hpke.PublicKey, error) {
	if len(public) != BoxPublicKeyLenV2 || public[0] != versionV2 || public[1] != suiteSealV2 {
		return nil, fmt.Errorf("e2ee: not a v2 box public key: need %d bytes beginning 02 01", BoxPublicKeyLenV2)
	}
	key, err := hpke.MLKEM1024P384().NewPublicKey(public[2:])
	if err != nil {
		return nil, fmt.Errorf("e2ee: v2 box public key: %w", err)
	}
	return key, nil
}

func keyIDV2(public []byte) [32]byte {
	h := sha256.New()
	h.Write([]byte(keyIDLabelV2))
	h.Write(public)
	return [32]byte(h.Sum(nil))
}

// sealInfoV2 is HPKE's info:
//
//	"rastrillo/crypto/v2/seal" ‖ 00 ‖ be32(len(context)) ‖ context ‖ be32(32) ‖ key id
func sealInfoV2(context string, recipientPublic []byte) []byte {
	id := keyIDV2(recipientPublic)
	info := append([]byte{}, sealInfoLabelV2...)
	info = appendFramedV2(info, []byte(context))
	return appendFramedV2(info, id[:])
}

// sealAADV2 is the AEAD's associated data:
//
//	"rastrillo/crypto/v2/seal-aad" ‖ 00 ‖ be32(2) ‖ 02 01 ‖ be32(1665) ‖ enc ‖ be32(len(aad)) ‖ aad
func sealAADV2(enc, aad []byte) []byte {
	framed := append([]byte{}, sealAADLabelV2...)
	framed = appendFramedV2(framed, []byte{versionV2, suiteSealV2})
	framed = appendFramedV2(framed, enc)
	return appendFramedV2(framed, aad)
}

func appendFramedV2(framed, part []byte) []byte {
	framed = binary.BigEndian.AppendUint32(framed, uint32(len(part)))
	return append(framed, part...)
}
