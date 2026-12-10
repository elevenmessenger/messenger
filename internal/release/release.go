// Package release is the server release feed: its channels, the signed
// manifest format, and the box-side bake window that paces installs.
//
// Releases are published to a public GitHub repo (the source repo is private,
// so an unauthenticated box can't read its releases — same reason the Mac app's
// Sparkle appcast lives there, see ios/release-mac.sh). Each build gets a
// `server-<ver>` release carrying the linux binary; a single rolling release
// tagged `server` carries manifest.json, the feed that says which version each
// channel (edge / beta / stable) currently points at.
//
// The manifest is a signed wrapper: {"payload": base64(JSON), "sig": base64}.
// The Ed25519 signature covers the exact base64 payload bytes (verify first,
// decode after), so there's no JSON canonicalisation to get wrong, and the
// payload carries each binary's sha256 — so the binaries need no separate
// signature and a tampered feed can't repoint a channel at an unblessed build.
// generated_at is stamped at signing time; the box updater persists the last
// value it accepted and refuses older manifests, so a replayed stale feed can't
// downgrade the fleet (an intentional channel pull-back re-signs with a newer
// timestamp and still applies).
//
// Publishing/promotion tooling: deploy/release-server.sh (design + trust model:
// docs/server-releases.md). The private key stays with the operator
// (LCHAT_RELEASE_KEY_FILE); only the public key is baked in below.
package release

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	"lchat/internal/cli"
	"lchat/internal/envvar"
)

// channels is the fixed channel set, riskiest first. edge tracks main,
// beta is near-stable, stable is the slowest (and longest-baked) rung.
var channels = []string{"edge", "beta", "stable"}

// DefaultChannel is what an instance follows until its admin picks one, and
// what the control plane (LCHAT_CONTROL_CHANNEL) follows unless a box says
// otherwise. It is edge: with a handful of spaces, beta/stable's 24h/72h bake
// windows (bake.go) turned every fix into a multi-day wait for the people it
// was for, while the risk they hedge is carried by an operator who can pull a
// release back in minutes. "edge IS production" is also the CARLOS platform's
// default (docs/server-releases.md § Channels). beta and stable stay available,
// bake windows intact, for anyone who explicitly opts into the slower rungs.
const DefaultChannel = "edge"

// EdgeOnly suspends the beta and stable rungs (Paul, 2026-11-09): until the
// fleet has settled on Carloku, where edge IS production, every instance and
// the control plane follow edge, whatever channel an admin picked. Picks are
// still stored, so turning this off hands each space its own channel back.
// It also skips beta/stable's bake windows, which is the point: one release
// path, `ops publish`, reaching everyone. A var only so tests can exercise the
// rungs (internal/messenger/edgeonly_test.go turns it off for the package).
var EdgeOnly = true

// FollowedChannel is the channel a stored pick actually follows: the pick
// itself, or edge while EdgeOnly holds. "off" (the control plane's opt-out)
// and unknown values pass through for their callers' own handling.
func FollowedChannel(c string) string {
	if EdgeOnly && ValidChannel(c) {
		return "edge"
	}
	return c
}

func ValidChannel(c string) bool {
	for _, v := range channels {
		if c == v {
			return true
		}
	}
	return false
}

// PubKeyB64 is the Ed25519 public key server releases are signed with
// (the private half lives in 1Password, never in the repo). A var so tests can
// swap in their own trust root, and `release verify --pubkey` can override it.
var PubKeyB64 = "6pL2QKDCfXqcYGR6Vr5uUZZKrpV6YVwg9rV0Okb8LY8="

// ManifestURL is where the box updater and instances look for the feed.
// Env-overridable so tests and canaries can point at a local server.
var ManifestURL = envvar.Or("LCHAT_UPDATE_MANIFEST_URL",
	"https://github.com/elevenmessenger/releases/releases/download/server/manifest.json")

// MirrorURL is the optional second home for the feed — a plain HTTPS
// base (e.g. https://<bucket>.s3.<region>.amazonaws.com/releases) that
// deploy/release-server.sh keeps in sync when LCHAT_RELEASE_MIRROR_BUCKET is
// set at publish time. GitHub's asset CDN has served freshly-clobbered
// manifests stale (and brand-new binaries 404) for minutes after a publish,
// and that feed is the whole fleet's update path — the mirror exists purely
// for availability. It needs no integrity trust of its own: everything
// fetched from it passes the exact same Ed25519 signature and sha256 checks
// as the primary, so a compromised mirror can only cause a refusal, never an
// install. Empty (the default) disables all mirror behaviour.
var MirrorURL = envvar.Or("LCHAT_RELEASE_MIRROR_URL", "")

// MirrorManifestURL is where a mirror base keeps the feed itself.
func MirrorManifestURL(base string) string {
	return strings.TrimRight(base, "/") + "/manifest.json"
}

// MirrorBinaryURL maps a binary's primary URL onto the mirror, which stores
// each artifact under its last two path segments
// (server-<ver>/lchat-linux-<arch> — the GitHub layout, copied verbatim by
// release-server.sh). "" when the primary URL doesn't have that shape.
func MirrorBinaryURL(base, primary string) string {
	u, err := url.Parse(primary)
	if err != nil {
		return ""
	}
	segs := strings.Split(strings.Trim(u.Path, "/"), "/")
	if len(segs) < 2 || segs[len(segs)-2] == "" || segs[len(segs)-1] == "" {
		return ""
	}
	return strings.TrimRight(base, "/") + "/" + segs[len(segs)-2] + "/" + segs[len(segs)-1]
}

type Entry struct {
	Version string `json:"version"`
	// The flat fields are the amd64 binary — kept flat (not per-arch keyed) so
	// manifests stay readable by every updater already in the fleet.
	URL    string `json:"url"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size,omitempty"`
	// Optional arm64 build of the same version; absent on releases published
	// before arm64 support (an arm64 box then skips the version, never
	// installs the wrong arch).
	ARM64URL    string `json:"arm64_url,omitempty"`
	ARM64SHA256 string `json:"arm64_sha256,omitempty"`
	ARM64Size   int64  `json:"arm64_size,omitempty"`
	Notes       string `json:"notes,omitempty"`
	PublishedAt string `json:"published_at,omitempty"`
	// Semver is the human version stamped at publish time (deploy/SERVER_SEMVER
	// via release-server.sh); Version stays the artifact id (the git short sha).
	// Optional and additive — old updaters ignore it — but it's what major
	// pinning (update_major) evaluates, so a semver-less entry HOLDS a
	// major-pinned instance rather than moving it (fail closed).
	Semver string `json:"semver,omitempty"`
	// Services are the sibling-service binaries (connect broker, push relay,
	// home server) published beside this build. Their shas ride the SIGNED
	// manifest — never the loose .sha256 assets — so the box's service
	// converge (internal/fleet/updaterservices.go) trusts nothing the signature doesn't
	// cover. Additive: absent on pre-feature releases, ignored by old
	// updaters, and a rebuilt promote entry (release-server.sh's asset-rebuild
	// path) carries none — the converge then simply skips.
	Services map[string]ServiceBuild `json:"services,omitempty"`
}

// ServiceBuild is one sibling-service binary of a release, per arch — the
// same flat-amd64 + optional-arm64 shape as Entry, for the same
// old-updater-compatibility reason.
type ServiceBuild struct {
	URL         string `json:"url"`
	SHA256      string `json:"sha256"`
	Size        int64  `json:"size,omitempty"`
	ARM64URL    string `json:"arm64_url,omitempty"`
	ARM64SHA256 string `json:"arm64_sha256,omitempty"`
	ARM64Size   int64  `json:"arm64_size,omitempty"`
}

func (s ServiceBuild) ForArch(goarch string) (url, sha string, ok bool) {
	switch goarch {
	case "amd64":
		return s.URL, s.SHA256, s.URL != ""
	case "arm64":
		return s.ARM64URL, s.ARM64SHA256, s.ARM64URL != ""
	}
	return "", "", false
}

// forArch resolves the binary for a GOARCH: amd64 is the flat fields, arm64
// the optional ones (ok=false when a release has no build for that arch).
func (e Entry) ForArch(goarch string) (url, sha string, ok bool) {
	switch goarch {
	case "amd64":
		return e.URL, e.SHA256, true
	case "arm64":
		return e.ARM64URL, e.ARM64SHA256, e.ARM64URL != ""
	}
	return "", "", false
}

type Manifest struct {
	Schema      int              `json:"schema"`
	GeneratedAt time.Time        `json:"generated_at"`
	Channels    map[string]Entry `json:"channels"`
}

// SignedManifest is the wire format: the signature covers the exact base64
// payload string, so verification never depends on re-marshalling JSON.
type SignedManifest struct {
	Payload string `json:"payload"`
	Sig     string `json:"sig"`
}

func PubKey() (ed25519.PublicKey, error) {
	raw, err := base64.StdEncoding.DecodeString(PubKeyB64)
	if err != nil || len(raw) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("bad release public key (%d bytes, err %v)", len(raw), err)
	}
	return ed25519.PublicKey(raw), nil
}

// Validate rejects a payload that parsed but can't be acted on — an
// unknown schema, a channel outside the fixed set, or an entry whose version/
// sha256 the deploy machinery would choke on later.
func Validate(m *Manifest) error {
	if m.Schema != 1 {
		return fmt.Errorf("unsupported manifest schema %d", m.Schema)
	}
	if m.GeneratedAt.IsZero() {
		return fmt.Errorf("manifest has no generated_at")
	}
	for ch, e := range m.Channels {
		if !ValidChannel(ch) {
			return fmt.Errorf("unknown channel %q", ch)
		}
		if !ValidVersion(e.Version) || e.Version == "dev" {
			return fmt.Errorf("channel %s: invalid version %q", ch, e.Version)
		}
		if !strings.HasPrefix(e.URL, "https://") && !isLoopbackURL(e.URL) {
			return fmt.Errorf("channel %s: binary URL must be https (%q)", ch, e.URL)
		}
		if raw, err := hex.DecodeString(e.SHA256); err != nil || len(raw) != sha256.Size {
			return fmt.Errorf("channel %s: sha256 must be %d hex chars", ch, sha256.Size*2)
		}
		// The arm64 build is optional, but when present it obeys the same rules.
		if e.ARM64URL != "" || e.ARM64SHA256 != "" {
			if !strings.HasPrefix(e.ARM64URL, "https://") && !isLoopbackURL(e.ARM64URL) {
				return fmt.Errorf("channel %s: arm64 URL must be https (%q)", ch, e.ARM64URL)
			}
			if raw, err := hex.DecodeString(e.ARM64SHA256); err != nil || len(raw) != sha256.Size {
				return fmt.Errorf("channel %s: arm64 sha256 must be %d hex chars", ch, sha256.Size*2)
			}
		}
		if e.Semver != "" {
			if _, ok := SemverMajor(e.Semver); !ok {
				return fmt.Errorf("channel %s: invalid semver %q", ch, e.Semver)
			}
		}
		for name, sb := range e.Services {
			if !serviceNameRe.MatchString(name) {
				return fmt.Errorf("channel %s: invalid service name %q", ch, name)
			}
			if !strings.HasPrefix(sb.URL, "https://") && !isLoopbackURL(sb.URL) {
				return fmt.Errorf("channel %s: service %s URL must be https (%q)", ch, name, sb.URL)
			}
			if raw, err := hex.DecodeString(sb.SHA256); err != nil || len(raw) != sha256.Size {
				return fmt.Errorf("channel %s: service %s sha256 must be %d hex chars", ch, name, sha256.Size*2)
			}
			if sb.ARM64URL != "" || sb.ARM64SHA256 != "" {
				if !strings.HasPrefix(sb.ARM64URL, "https://") && !isLoopbackURL(sb.ARM64URL) {
					return fmt.Errorf("channel %s: service %s arm64 URL must be https (%q)", ch, name, sb.ARM64URL)
				}
				if raw, err := hex.DecodeString(sb.ARM64SHA256); err != nil || len(raw) != sha256.Size {
					return fmt.Errorf("channel %s: service %s arm64 sha256 must be %d hex chars", ch, name, sha256.Size*2)
				}
			}
		}
	}
	return nil
}

// serviceNameRe pins service names to the boring lowercase words the box maps
// to /opt/lchat/<name> — anything fancier is a manifest bug, not a feature.
var serviceNameRe = regexp.MustCompile(`^[a-z][a-z0-9-]{0,31}$`)

// semverRe pins the plain MAJOR.MINOR.PATCH shape the release feed stamps —
// no pre-release/build suffixes until something actually needs them.
var semverRe = regexp.MustCompile(`^(\d{1,4})\.\d{1,4}\.\d{1,4}$`)

// SemverMajor extracts the major from a MAJOR.MINOR.PATCH string.
func SemverMajor(s string) (int, bool) {
	m := semverRe.FindStringSubmatch(s)
	if m == nil {
		return 0, false
	}
	n, err := strconv.Atoi(m[1])
	if err != nil {
		return 0, false
	}
	return n, true
}

// ValidMajor accepts what update_major may hold: empty (follow everything) or
// a bare major number ("1").
func ValidMajor(v string) bool {
	if v == "" {
		return true
	}
	if len(v) > 4 {
		return false
	}
	n, err := strconv.Atoi(v)
	return err == nil && n >= 0
}

// MajorHold returns a human reason when an instance pinned to a major must
// not follow a channel entry, "" when it may. Semantics are halt-and-notify:
// nothing above the pinned major installs, and a feed entry with no semver at
// all also holds — the pin is a promise not to cross a boundary, so an
// unlabelled release fails closed rather than sneaking past it. Older majors
// pass (a channel pull-back is never blocked).
func MajorHold(prefMajor string, e Entry) string {
	if prefMajor == "" {
		return ""
	}
	want, err := strconv.Atoi(prefMajor)
	if err != nil {
		// The pref readers clear garbled values ("a garbled pin must not freeze
		// anything silently") — belt and braces here.
		return ""
	}
	if e.Semver == "" {
		return fmt.Sprintf("%s carries no semver but this instance is pinned to major %d — held (publish with a semver, or clear the major pin)",
			e.Version, want)
	}
	got, ok := SemverMajor(e.Semver)
	if !ok {
		// Validate rejects malformed semvers, so this is unreachable —
		// but an unparseable label must hold, never pass, a pinned instance.
		return fmt.Sprintf("%s has unparseable semver %q — held", e.Version, e.Semver)
	}
	if got > want {
		return fmt.Sprintf("v%s (%s) crosses pinned major %d — held (raise or clear the major pin to take it)",
			e.Semver, e.Version, want)
	}
	return ""
}

// isLoopbackURL allows plain-http binary URLs only on loopback — local feeds
// and tests; anything remote must be https.
func isLoopbackURL(u string) bool {
	p, err := url.Parse(u)
	if err != nil || p.Scheme != "http" {
		return false
	}
	h := p.Hostname()
	return h == "localhost" || h == "127.0.0.1" || h == "::1"
}

// Sign stamps generated_at (now — this is what makes replayed
// old feeds detectable) and wraps the payload in the signed wire format.
func Sign(priv ed25519.PrivateKey, m *Manifest) ([]byte, error) {
	m.Schema = 1
	m.GeneratedAt = time.Now().UTC().Truncate(time.Second)
	if err := Validate(m); err != nil {
		return nil, err
	}
	payload, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return nil, err
	}
	b64 := base64.StdEncoding.EncodeToString(payload)
	sig := ed25519.Sign(priv, []byte(b64))
	return json.MarshalIndent(SignedManifest{
		Payload: b64,
		Sig:     base64.StdEncoding.EncodeToString(sig),
	}, "", "  ")
}

// Verify checks the signature against pub and only then decodes
// and validates the payload. Everything the caller acts on came from under the
// signature.
func Verify(pub ed25519.PublicKey, wrapper []byte) (*Manifest, error) {
	var sm SignedManifest
	if err := json.Unmarshal(wrapper, &sm); err != nil {
		return nil, fmt.Errorf("manifest wrapper: %v", err)
	}
	sig, err := base64.StdEncoding.DecodeString(sm.Sig)
	if err != nil {
		return nil, fmt.Errorf("manifest sig: %v", err)
	}
	if !ed25519.Verify(pub, []byte(sm.Payload), sig) {
		return nil, fmt.Errorf("manifest signature verification failed")
	}
	payload, err := base64.StdEncoding.DecodeString(sm.Payload)
	if err != nil {
		return nil, fmt.Errorf("manifest payload: %v", err)
	}
	var m Manifest
	if err := json.Unmarshal(payload, &m); err != nil {
		return nil, fmt.Errorf("manifest payload: %v", err)
	}
	if err := Validate(&m); err != nil {
		return nil, err
	}
	return &m, nil
}

// readKey loads the operator's signing key: a file holding the base64
// Ed25519 seed (written by `lchat release keygen`).
func readKey(path string) (ed25519.PrivateKey, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return parseSeed(string(raw), path)
}

// parseSeed turns a base64 seed — from a key file or the
// LCHAT_RELEASE_KEY env var — into the signing key. src only names the
// origin in the error.
func parseSeed(b64, src string) (ed25519.PrivateKey, error) {
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
	if err != nil || len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("%s: expected a base64 %d-byte Ed25519 seed", src, ed25519.SeedSize)
	}
	return ed25519.NewKeyFromSeed(seed), nil
}

// RunCmd: `lchat release keygen|sign|verify|payload` — the signing side of
// the release feed, kept in the binary so the publisher and the box updater
// share the exact same format code.
func RunCmd(args []string) {
	if len(args) == 0 {
		cli.Die("release: subcommand required: keygen | sign | verify | payload")
	}
	switch args[0] {
	case "keygen":
		runKeygen(args[1:])
	case "sign":
		runSign(args[1:])
	case "verify":
		runVerify(args[1:])
	case "payload":
		runPayload(args[1:])
	default:
		cli.Die("release: unknown subcommand %q (keygen | sign | verify | payload)", args[0])
	}
}

// runKeygen writes the private seed to --out (0600) and prints the
// public key for baking into release.go. Refuses to overwrite an existing key.
func runKeygen(args []string) {
	fs := flag.NewFlagSet("release keygen", flag.ExitOnError)
	out := fs.String("out", "", "file to write the base64 private seed to (required)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))
	if *out == "" {
		cli.Die("release keygen: --out <file> is required")
	}
	if _, err := os.Stat(*out); err == nil {
		cli.Die("release keygen: %s already exists — refusing to overwrite a signing key", *out)
	}
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		cli.Die("release keygen: %v", err)
	}
	seed := base64.StdEncoding.EncodeToString(priv.Seed())
	if err := os.WriteFile(*out, []byte(seed+"\n"), 0o600); err != nil {
		cli.Die("release keygen: %v", err)
	}
	fmt.Printf("private seed written to %s — store it in the password manager, never in the repo\n", *out)
	fmt.Printf("public key (bake into release.go releasePubKeyB64):\n%s\n", base64.StdEncoding.EncodeToString(pub))
}

// runSign: payload JSON in, signed wrapper out. Stamps generated_at, so
// re-signing an edited payload always moves the feed's clock forward.
func runSign(args []string) {
	fs := flag.NewFlagSet("release sign", flag.ExitOnError)
	keyFile := fs.String("key", envvar.Or("LCHAT_RELEASE_KEY_FILE", ""), "signing key file from `release keygen` (env: LCHAT_RELEASE_KEY_FILE; or put the seed itself in LCHAT_RELEASE_KEY and skip the file)")
	in := fs.String("in", "", "payload JSON to sign (the {channels: ...} document; required)")
	out := fs.String("out", "", "where to write the signed manifest (default: stdout)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))
	if *in == "" {
		cli.Die("release sign: --in is required")
	}
	// The key value itself in the environment beats any file: the seed goes
	// secret manager -> shell variable -> this process's memory, and never
	// touches disk (not even a tmp copy). The file path stays as the
	// fallback for older flows.
	var priv ed25519.PrivateKey
	var err error
	if envKey := strings.TrimSpace(os.Getenv("LCHAT_RELEASE_KEY")); envKey != "" {
		priv, err = parseSeed(envKey, "LCHAT_RELEASE_KEY")
	} else if *keyFile != "" {
		priv, err = readKey(*keyFile)
	} else {
		cli.Die("release sign: set LCHAT_RELEASE_KEY (the base64 seed) or pass --key <file>")
	}
	if err != nil {
		cli.Die("release sign: %v", err)
	}
	raw, err := os.ReadFile(*in)
	if err != nil {
		cli.Die("release sign: %v", err)
	}
	var m Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		cli.Die("release sign: %s: %v", *in, err)
	}
	wrapper, err := Sign(priv, &m)
	if err != nil {
		cli.Die("release sign: %v", err)
	}
	if *out == "" {
		fmt.Println(string(wrapper))
		return
	}
	if err := os.WriteFile(*out, append(wrapper, '\n'), 0o644); err != nil {
		cli.Die("release sign: %v", err)
	}
	fmt.Printf("signed manifest written to %s (generated_at %s)\n", *out, m.GeneratedAt.Format(time.RFC3339))
}

// runVerify checks a signed manifest against the baked public key (or
// --pubkey) and prints the channel table — the same check the box updater runs.
func runVerify(args []string) {
	fs := flag.NewFlagSet("release verify", flag.ExitOnError)
	in := fs.String("in", "", "signed manifest to verify (required)")
	pubB64 := fs.String("pubkey", "", "base64 public key to verify against (default: the baked release key)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))
	if *in == "" {
		cli.Die("release verify: --in <file> is required")
	}
	if *pubB64 != "" {
		PubKeyB64 = *pubB64
	}
	pub, err := PubKey()
	if err != nil {
		cli.Die("release verify: %v", err)
	}
	raw, err := os.ReadFile(*in)
	if err != nil {
		cli.Die("release verify: %v", err)
	}
	m, err := Verify(pub, raw)
	if err != nil {
		cli.Die("release verify: %v", err)
	}
	fmt.Printf("ok — signed %s\n", m.GeneratedAt.Format(time.RFC3339))
	for _, ch := range channels {
		if e, ok := m.Channels[ch]; ok {
			fmt.Printf("  %-6s %s  %s\n", ch, e.Version, e.URL)
		} else {
			fmt.Printf("  %-6s (unset)\n", ch)
		}
	}
}

// runPayload extracts (and verifies) the payload JSON from a signed
// manifest, so release-server.sh can edit channel pointers with jq and re-sign.
func runPayload(args []string) {
	fs := flag.NewFlagSet("release payload", flag.ExitOnError)
	in := fs.String("in", "", "signed manifest to read (required)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))
	if *in == "" {
		cli.Die("release payload: --in <file> is required")
	}
	pub, err := PubKey()
	if err != nil {
		cli.Die("release payload: %v", err)
	}
	raw, err := os.ReadFile(*in)
	if err != nil {
		cli.Die("release payload: %v", err)
	}
	m, err := Verify(pub, raw)
	if err != nil {
		cli.Die("release payload: %v", err)
	}
	out, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		cli.Die("release payload: %v", err)
	}
	fmt.Println(string(out))
}

// versionRe keeps a version usable as a directory name (no slashes, no traversal).
var versionRe = regexp.MustCompile(`^[a-zA-Z0-9._-]+$`)

func ValidVersion(v string) bool {
	return v != "" && len(v) <= 64 && v != "." && v != ".." && versionRe.MatchString(v)
}
