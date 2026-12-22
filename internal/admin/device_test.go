package admin

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"testing"
)

// device is a browser with a passkey in software: enough of WebAuthn (ES256,
// no attestation) to go through the real library on the server.
type device struct {
	t      *testing.T
	site   string // where requests go
	origin string // what the browser believes it's on
	http   *http.Client
	key    *ecdsa.PrivateKey
	id     []byte
	handle string
}

func newDevice(t *testing.T, ts *httptest.Server, s *server) *device {
	jar, _ := cookiejar.New(nil)
	return &device{t: t, site: ts.URL, origin: s.origin, http: &http.Client{Jar: jar, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}}
}

func (d *device) post(path string, body any) (int, map[string]any) {
	d.t.Helper()
	raw, _ := json.Marshal(body)
	res, err := d.http.Post(d.site+path, "application/json", bytes.NewReader(raw))
	if err != nil {
		d.t.Fatal(err)
	}
	defer res.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(res.Body).Decode(&out)
	return res.StatusCode, out
}

func (d *device) get(path string) (*http.Response, string) {
	d.t.Helper()
	res, err := d.http.Get(d.site + path)
	if err != nil {
		d.t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res, string(b)
}

func (d *device) clientData(kind string, options map[string]any) []byte {
	pk := options["publicKey"].(map[string]any)
	b, _ := json.Marshal(map[string]any{"type": kind, "challenge": pk["challenge"], "origin": d.origin})
	return b
}

// authData: the site's hash, "present and verified" flags, a use count, and,
// when the key is new, the key.
func (d *device) authData(fresh bool) []byte {
	h := sha256.Sum256([]byte("localhost"))
	out := append(h[:], 0x05, 0, 0, 0, 0)
	if !fresh {
		return out
	}
	out[32] |= 0x40
	out = append(out, make([]byte, 16)...)
	out = binary.BigEndian.AppendUint16(out, uint16(len(d.id)))
	out = append(out, d.id...)
	pub, _ := d.key.PublicKey.Bytes() // 0x04 || x || y
	// COSE key as CBOR: {1: 2, 3: -7, -1: 1, -2: x, -3: y}
	out = append(out, 0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20)
	out = append(out, pub[1:33]...)
	out = append(out, 0x22, 0x58, 0x20)
	return append(out, pub[33:]...)
}

// setUp follows an operator link's code to the end.
func (d *device) setUp(code string) (int, map[string]any) {
	d.t.Helper()
	status, opts := d.post("/api/join/begin", map[string]string{"code": code})
	if status != http.StatusOK {
		return status, opts
	}
	return d.finishSetUp(opts)
}

func (d *device) finishSetUp(opts map[string]any) (int, map[string]any) {
	d.key, _ = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	d.id = make([]byte, 16)
	_, _ = rand.Read(d.id)
	d.handle = opts["publicKey"].(map[string]any)["user"].(map[string]any)["id"].(string)
	auth := d.authData(true)
	// CBOR: {"fmt": "none", "attStmt": {}, "authData": bytes}
	att := append([]byte{0xa3, 0x63}, "fmt"...)
	att = append(append(att, 0x64), "none"...)
	att = append(append(att, 0x67), "attStmt"...)
	att = append(append(att, 0xa0, 0x68), "authData"...)
	att = append(binary.BigEndian.AppendUint16(append(att, 0x59), uint16(len(auth))), auth...)
	return d.post("/api/join/finish", map[string]any{"id": b64(d.id), "rawId": b64(d.id), "type": "public-key",
		"response": map[string]any{"clientDataJSON": b64(d.clientData("webauthn.create", opts)), "attestationObject": b64(att)}})
}

func (d *device) answer(opts map[string]any) map[string]any {
	client, auth := d.clientData("webauthn.get", opts), d.authData(false)
	ch := sha256.Sum256(client)
	digest := sha256.Sum256(append(append([]byte{}, auth...), ch[:]...))
	sig, _ := ecdsa.SignASN1(rand.Reader, d.key, digest[:])
	return map[string]any{"id": b64(d.id), "rawId": b64(d.id), "type": "public-key", "response": map[string]any{
		"clientDataJSON": b64(client), "authenticatorData": b64(auth), "signature": b64(sig), "userHandle": d.handle}}
}

func (d *device) signIn() (int, map[string]any) {
	d.t.Helper()
	_, opts := d.post("/api/signin/begin", nil)
	return d.post("/api/signin/finish", d.answer(opts))
}

func (d *device) signedIn() bool {
	res, _ := d.get("/overview")
	return res.StatusCode == http.StatusOK
}
