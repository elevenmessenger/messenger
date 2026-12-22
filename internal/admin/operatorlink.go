package admin

// 🤖 Operator links: how a person on the operator list sets up a device.
//
// An operator's own machine signs the link and the server only checks it, so
// nothing on the server, its config included, can let a new person in. The
// link names someone already on the list, works once and expires. It travels
// in the #fragment, which browsers never send, so no log anywhere has it.

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"lchat/internal/cli"
)

type linkClaims struct {
	Email   string `json:"e"`
	Expires int64  `json:"x"`
	Nonce   string `json:"n"`
	// Replace: this device takes the place of every other one they had.
	Replace bool `json:"r,omitempty"`
}

var errLink = errors.New("operator link: not valid")

func b64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// linkMessage is what gets signed. The site's address is part of it, so a
// link made for a test site can't open the real one.
func linkMessage(origin string, payload []byte) []byte {
	return []byte("eleven-admin-operator-link\n" + origin + "\n" + string(payload))
}

func mintLink(key ed25519.PrivateKey, origin string, c linkClaims) (string, error) {
	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	c.Nonce = b64(nonce)
	payload, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	return origin + "/join#" + b64(payload) + "." + b64(ed25519.Sign(key, linkMessage(origin, payload))), nil
}

// openLink checks a link's code: signature, date, not used yet, and still
// naming someone on the operator list.
func (s *server) openLink(code string) (linkClaims, operator, error) {
	var c linkClaims
	head, tail, _ := strings.Cut(code, ".")
	payload, err1 := base64.RawURLEncoding.DecodeString(head)
	sig, err2 := base64.RawURLEncoding.DecodeString(tail)
	if err1 != nil || err2 != nil || !ed25519.Verify(s.linkKey, linkMessage(s.origin, payload), sig) ||
		json.Unmarshal(payload, &c) != nil || s.now().Unix() > c.Expires {
		return c, operator{}, errLink
	}
	op, ok := s.operator(c.Email)
	if used, err := s.db.isSpent("link:" + c.Nonce); err != nil || used || !ok {
		return c, op, errors.Join(errLink, err)
	}
	return c, op, nil
}

// runKeygen is `lchat admin keygen --out <file>`: the private half goes to the
// file, the public half (the server's setting) to the screen.
func runKeygen(args []string) {
	fs := flag.NewFlagSet("admin keygen", flag.ExitOnError)
	out := fs.String("out", "", "file to write the private key to (required; must not exist)")
	_ = fs.Parse(args)
	if *out == "" {
		cli.Die("admin keygen: --out <file> is required")
	}
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		cli.Die("admin keygen: %v", err)
	}
	f, err := os.OpenFile(*out, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		cli.Die("admin keygen: %v", err)
	}
	if _, err = fmt.Fprintln(f, base64.StdEncoding.EncodeToString(priv.Seed())); err == nil {
		err = f.Close()
	}
	if err != nil {
		cli.Die("admin keygen: %v", err)
	}
	fmt.Println("LCHAT_ADMIN_LINK_PUBLIC_KEY=" + base64.StdEncoding.EncodeToString(pub))
}

// runOperatorLink is `lchat admin operator-link`. The private key comes in the
// environment, never on the command line, where other processes could read it.
func runOperatorLink(args []string) {
	fs := flag.NewFlagSet("admin operator-link", flag.ExitOnError)
	origin := fs.String("origin", "https://admin.elevenmessenger.com", "the admin site's address")
	email := fs.String("email", "", "who it's for: their address in LCHAT_ADMIN_OPERATORS (required)")
	hours := fs.Int("hours", 24, "how long the link works")
	replace := fs.Bool("replace", false, "shut out the devices they set up before (a lost phone)")
	_ = fs.Parse(args)
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(os.Getenv("LCHAT_ADMIN_LINK_PRIVATE_KEY")))
	if err != nil || len(seed) != ed25519.SeedSize {
		cli.Die("admin operator-link: LCHAT_ADMIN_LINK_PRIVATE_KEY must hold the key `lchat admin keygen` wrote")
	}
	if *email == "" || *hours < 1 {
		cli.Die("admin operator-link: --email is required, and --hours must be at least 1")
	}
	link, err := mintLink(ed25519.NewKeyFromSeed(seed), strings.TrimRight(*origin, "/"), linkClaims{
		Email: strings.ToLower(*email), Expires: time.Now().Add(time.Duration(*hours) * time.Hour).Unix(), Replace: *replace,
	})
	if err != nil {
		cli.Die("admin operator-link: %v", err)
	}
	fmt.Println(link)
}
