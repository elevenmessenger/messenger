// 🤖 `eleven vault` — the CLI end of the Vault app (docs/locked-vaults.md).
// The terminal is just another E2EE member: it folds the same vault events the
// web reducer folds (internal/vault, pinned by test/event-vectors/vault.json)
// and emits the same events the web emits. On a LOCKED vault, values seal to
// the vault public key — so `set` never needs an unlock — and `get` opens the
// member's keychain wrap behind Touch ID (vaultkek_darwin.go; other builds
// refuse loudly).
//
// Secret values never ride argv (visible in `ps`/shell history): `set` reads a
// hidden prompt, a pipe, or --from-file. `get` prints the raw value to stdout
// for command substitution; everything else prints to stderr.
package main

import (
	"crypto/rand"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
	"unicode/utf8"

	"golang.org/x/term"

	"lchat/internal/e2ee"
	"lchat/internal/vault"
)

func runVault(spaces []*space, args []string) {
	if len(args) == 0 {
		vaultUsage()
		os.Exit(2)
	}
	verb, rest := args[0], args[1:]
	fs := flag.NewFlagSet("eleven vault "+verb, flag.ExitOnError)
	chat := fs.String("chat", "", "target a group chat's shared Vault (name substring, like `eleven chat`)")
	fromFile := fs.String("from-file", "", "`set`: read the value from a file (e.g. an .env) instead of prompting")
	label := fs.String("label", "", "`enroll`: how this key is listed in the vault's Access panel")
	dbPath := fs.String("db", "", "read a raw instance DB file OFFLINE (a copy of /data/<host>.db or an S3 replica restore) — no server involved; list/get only")
	fs.Usage = vaultUsage
	_ = fs.Parse(rest)
	rest = fs.Args()

	// Offline mode is deliberately read-only: writes belong on the live thread.
	if *dbPath != "" && verb != "list" && verb != "get" {
		die("only list and get work offline (-db) — %s needs the live space", verb)
	}

	switch verb {
	case "list":
		if *dbPath != "" {
			_, _, title, s := vaultOffline(spaces, *dbPath, *chat)
			vaultList(title, s)
			return
		}
		sp, tid, title := vaultTarget(spaces, *chat)
		vaultList(title, foldVault(sp, tid))
	case "get":
		if len(rest) != 1 {
			die("usage: eleven vault get [-chat c] [-db f] <name>")
		}
		if *dbPath != "" {
			host, tid, _, s := vaultOffline(spaces, *dbPath, *chat)
			vaultGet(host, tid, s, rest[0])
			return
		}
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultGet(spaceHost(sp.sess), tid, foldVault(sp, tid), rest[0])
	case "set":
		if len(rest) != 1 {
			die("usage: eleven vault set [-chat c] [-from-file f] <name>")
		}
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultSet(sp, tid, foldVault(sp, tid), rest[0], *fromFile)
	case "enroll":
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultEnroll(sp, tid, foldVault(sp, tid), *label)
	case "finish":
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultFinish(sp, tid, foldVault(sp, tid))
	case "approve":
		who := strings.Join(rest, " ")
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultApprove(sp, tid, foldVault(sp, tid), who)
	default:
		fmt.Fprintf(os.Stderr, "eleven: unknown vault command %q\n\n", verb)
		vaultUsage()
		os.Exit(2)
	}
}

func vaultUsage() {
	fmt.Fprint(os.Stderr, `usage: eleven vault <command> [flags]

commands:
  list                     names, who added them, and the vault's lock state
                           — never the values
  get <name>               print one value (a locked vault asks for Touch ID)
  set [-from-file f] <name>
                           store/overwrite a value — hidden prompt, piped
                           stdin, or a file; on a locked vault it seals to the
                           vault key with no unlock needed
  enroll [-label s]        ask for access to a locked vault from this machine
                           (mints a Touch ID-guarded key, posts the request)
  finish                   complete an approved enroll (one Touch ID)
  approve [who]            approve a pending request (needs your Touch ID key)

flags:
  -chat <needle>           target a group chat's shared Vault instead of your
                           personal one (substring match, like eleven chat)
  -db <file>               OFFLINE list/get from a raw instance DB — a copy of
                           /data/<host>.db or an S3 replica restore. No server
                           anywhere; your ~/.eleven key + Touch ID still apply.

Your personal Vault is the default target. Values print to stdout; everything
else goes to stderr, so VAR="$(eleven vault get name)" stays clean.
`)
}

// vaultTarget picks the vault thread: an explicit -chat needle resolves like
// `eleven chat`; otherwise the member's personal Vault app-thread (there is at
// most one per space — the app id rides inside the encrypted name_blob, so
// only members can even tell which thread that is).
func vaultTarget(spaces []*space, chatNeedle string) (*space, string, string) {
	if chatNeedle != "" {
		st := resolveThread(spaces, chatNeedle)
		return st.sp, st.t.ID, displayName(st.t)
	}
	var found []spaceThread
	for _, st := range allThreads(spaces) {
		if st.t.Kind == "self" && st.t.App == "vault" {
			found = append(found, st)
		}
	}
	switch len(found) {
	case 1:
		return found[0].sp, found[0].t.ID, displayName(found[0].t)
	case 0:
		die("no personal Vault yet — open the Vault app in the web app once, or target a group's vault with -chat")
	default:
		names := make([]string, len(found))
		for i, st := range found {
			names[i] = spaceHost(st.sp.sess)
		}
		die("you have a personal Vault in several spaces (%s) — pick one with -chat '<space host>/vault'", strings.Join(names, ", "))
	}
	panic("unreachable")
}

func foldVault(sp *space, threadID string) vault.State {
	events, err := sp.c.Events(threadID, "vault.")
	if err != nil {
		die("%v", err)
	}
	return vault.FoldAll(events)
}

// vaultOffline is the -db path (docs/locked-vaults.md "Offline restore — the
// hard gate"): resolve and fold a vault from a raw instance DB file with no
// server anywhere. The identity comes from ~/.eleven exactly as online — the
// DB tells us which session file is a member (users.public_key); that
// session's private key unwraps the thread key; Touch ID still gates sealed
// values through the same keychain account the live path uses.
func vaultOffline(spaces []*space, dbPath, chatNeedle string) (host, threadID, title string, s vault.State) {
	o, err := vault.OpenOffline(dbPath)
	if err != nil {
		die("%v", err)
	}
	defer o.Close()
	type hit struct {
		sp  *space
		uid string
	}
	var hits []hit
	for _, sp := range spaces {
		uid, err := o.UserID(sp.sess.UserPub)
		if err != nil {
			die("%v", err)
		}
		if uid != "" {
			hits = append(hits, hit{sp, uid})
		}
	}
	switch len(hits) {
	case 1:
		// exactly one identity opens this DB — the normal case
	case 0:
		die("none of this terminal's identities are members of %s — its users table has no matching public key", dbPath)
	default:
		die("several identities match %s — scope to one with -session", dbPath)
	}
	sp, uid := hits[0].sp, hits[0].uid
	threads, err := o.Threads(uid, sp.sess.UserPriv)
	if err != nil {
		die("%v", err)
	}
	needle := strings.ToLower(strings.TrimSpace(chatNeedle))
	var found []vault.OfflineThread
	for _, t := range threads {
		if needle == "" {
			if t.Kind == "self" && t.App == "vault" {
				found = append(found, t)
			}
		} else if strings.Contains(strings.ToLower(t.Name), needle) || t.ID == chatNeedle {
			found = append(found, t)
		}
	}
	switch len(found) {
	case 1:
		// fall through
	case 0:
		if needle == "" {
			die("no personal Vault in %s — a group's vault needs -chat", dbPath)
		}
		die("no thread matches %q in %s", chatNeedle, dbPath)
	default:
		die("%q matches several threads in %s — be more specific", chatNeedle, dbPath)
	}
	t := found[0]
	state, err := o.FoldVault(t.ID, t.Key)
	if err != nil {
		die("%v", err)
	}
	name := t.Name
	if name == "" {
		name = "Vault"
	}
	return spaceHost(sp.sess), t.ID, name + " (offline: " + dbPath + ")", state
}

func vaultList(title string, s vault.State) {
	lock := "not locked — values are E2EE to members, with no biometric gate"
	if s.Keyring != nil {
		keys := "1 key"
		if n := len(s.Keyring.Wraps); n != 1 {
			keys = fmt.Sprintf("%d keys", n)
		}
		lock = "LOCKED · " + keys
		if n := len(s.Keyring.Requests); n == 1 {
			lock += " · 1 pending request"
		} else if n > 1 {
			lock += fmt.Sprintf(" · %d pending requests", n)
		}
	}
	fmt.Fprintf(os.Stderr, "%s — %s\n", title, lock)
	if len(s.Items) == 0 {
		fmt.Fprintln(os.Stderr, "no secrets yet — `eleven vault set <name>` stores one")
		return
	}
	items := append([]vault.Item(nil), s.Items...)
	sort.Slice(items, func(i, j int) bool { return strings.ToLower(items[i].Name) < strings.ToLower(items[j].Name) })
	for _, it := range items {
		marker := " " // plaintext (inside the E2EE thread)
		if it.Sealed != "" {
			marker = "🔒"
		} else if s.Keyring != nil {
			marker = "!" // a locked vault holding a stale unsealed value
		}
		line := fmt.Sprintf("%s %-28s added by %s %s", marker, clip(it.Name, 28), orSomeone(it.ByName), relTime(it.At/1000))
		if it.UpdatedAt > 0 {
			line += fmt.Sprintf(" · updated by %s %s", orSomeone(it.UpdatedByName), relTime(it.UpdatedAt/1000))
		}
		fmt.Println(line)
	}
	if s.Keyring != nil {
		for _, r := range s.Keyring.Requests {
			state := "wants access — `eleven vault approve`, or approve in the app"
			if r.Granted != "" {
				state = "granted — waiting for them to finish"
			}
			fmt.Fprintf(os.Stderr, "· request from %s: %s\n", orSomeone(r.ByName), state)
		}
	}
}

func vaultGet(host, threadID string, s vault.State, name string) {
	it := s.FindItem(name)
	if it == nil {
		die("no secret named %q — `eleven vault list` shows what's there", name)
	}
	value := it.Value
	if it.Sealed != "" {
		priv := unlockVaultPriv(host, threadID, s)
		var env struct {
			V string `json:"v"`
		}
		if err := e2ee.OpenSealed(it.Sealed, priv, &env); err != nil {
			die("%q won't open with this vault's key — it may have been sealed to an older one", name)
		}
		value = env.V
	}
	// The raw value on stdout (everything else rides stderr), newline-terminated
	// for the shell; $(…) substitution strips it.
	if _, err := io.WriteString(os.Stdout, value); err != nil {
		die("%v", err)
	}
	if !strings.HasSuffix(value, "\n") {
		fmt.Println()
	}
}

func vaultSet(sp *space, threadID string, s vault.State, name, fromFile string) {
	value := readSecretValue(name, fromFile)
	if value == "" {
		die("an empty value would be a confusing secret — nothing stored")
	}
	event := map[string]any{"aid": newID(), "label": name}
	if s.Keyring != nil {
		sealed, err := e2ee.SealForPub(s.Keyring.Pub, map[string]string{"v": value})
		if err != nil {
			die("seal: %v", err)
		}
		event["sealed"] = sealed
	} else {
		event["value"] = value
	}
	verb := "Stored"
	if existing := s.FindItem(name); existing != nil {
		event["type"], event["id"] = "vault.change", existing.ID
		verb = "Updated"
	} else {
		event["type"], event["id"] = "vault.add", newID()
	}
	if err := sp.c.SendEvent(threadID, event); err != nil {
		die("%v", err)
	}
	if s.Keyring != nil {
		fmt.Fprintf(os.Stderr, "%s %q — sealed to the vault key (reading it back needs an unlock).\n", verb, name)
	} else {
		fmt.Fprintf(os.Stderr, "%s %q. This vault isn't locked — values are E2EE to members, but any signed-in device can read them. Lock it from the app for the biometric gate.\n", verb, name)
	}
}

// vaultEnroll asks for access from this machine: mint (or reuse) the Touch
// ID-guarded keychain KEK, publish an ephemeral public key to be granted to,
// and keep the ephemeral private half in the request itself — sealed under the
// KEK, so only this machine (plus a biometric) can finish.
func vaultEnroll(sp *space, threadID string, s vault.State, label string) {
	if s.Keyring == nil {
		die("this vault isn't locked yet — lock it in the app first (the first key is a passkey ceremony)")
	}
	if label == "" {
		host, _ := os.Hostname()
		label = strings.TrimSpace(sp.sess.Name + " — CLI @ " + host)
	}
	kek, err := vaultKEK(kekAccount(spaceHost(sp.sess), threadID), true)
	if err != nil {
		die("%v", err)
	}
	eph, err := e2ee.GenerateUserKeypair()
	if err != nil {
		die("%v", err)
	}
	ephWrapped, err := wrapUnderKEK(kek, eph.PrivateKey)
	if err != nil {
		die("%v", err)
	}
	err = sp.c.SendEvent(threadID, map[string]any{
		"type": "vault.request", "aid": newID(), "rid": newID(),
		"pub": eph.PublicKey, "ephWrapped": ephWrapped, "kind": "keychain", "label": label,
	})
	if err != nil {
		die("%v", err)
	}
	fmt.Fprintln(os.Stderr, "Access requested. Anyone who can unlock the vault approves it (in the app's Access panel, or `eleven vault approve` on their machine) — then run `eleven vault finish` here.")
}

// vaultFinish completes an approved request: the keychain KEK (one Touch ID)
// opens the request's ephemeral key, the ephemeral key opens the grant, and a
// durable keychain wrap goes into the keyring.
func vaultFinish(sp *space, threadID string, s vault.State) {
	if s.Keyring == nil {
		die("this vault isn't locked")
	}
	me, err := sp.c.Me()
	if err != nil {
		die("%v", err)
	}
	var req *vault.Request
	for i := range s.Keyring.Requests {
		r := &s.Keyring.Requests[i]
		if r.By == me && r.Kind == "keychain" {
			req = r
		}
	}
	if req == nil {
		die("no pending CLI request here — `eleven vault enroll` first")
	}
	if req.Granted == "" {
		die("your request hasn't been approved yet — someone who can unlock the vault has to approve it")
	}
	kek, err := vaultKEK(kekAccount(spaceHost(sp.sess), threadID), false)
	if err != nil {
		die("%v", err)
	}
	ephPriv, err := openUnderKEK(kek, req.EphWrapped)
	if err != nil {
		die("couldn't open the request's key with this machine's keychain — was the request made on another machine?")
	}
	priv, err := e2ee.UnwrapThreadKey(req.Granted, ephPriv)
	if err != nil {
		die("the grant doesn't match this request — ask for a fresh approval")
	}
	wrapped, err := wrapUnderKEK(kek, priv)
	if err != nil {
		die("%v", err)
	}
	err = sp.c.SendEvent(threadID, map[string]any{
		"type": "vault.enroll", "aid": newID(), "rid": req.ID,
		"wrap": map[string]any{"id": newID(), "kind": "keychain", "label": req.Label, "wrapped": wrapped},
	})
	if err != nil {
		die("%v", err)
	}
	fmt.Fprintln(os.Stderr, "You're in — this machine now unlocks the vault with Touch ID (`eleven vault get <name>`).")
}

// vaultApprove grants a pending request: this machine's keychain wrap opens
// the vault key (one Touch ID), which wraps to the requester's ephemeral key.
func vaultApprove(sp *space, threadID string, s vault.State, who string) {
	if s.Keyring == nil {
		die("this vault isn't locked")
	}
	var pending []vault.Request
	for _, r := range s.Keyring.Requests {
		if r.Granted == "" && (who == "" || strings.Contains(strings.ToLower(r.ByName+" "+r.Label), strings.ToLower(who))) {
			pending = append(pending, r)
		}
	}
	switch len(pending) {
	case 0:
		die("no matching pending request — `eleven vault list` shows them")
	case 1:
		// fall through
	default:
		names := make([]string, len(pending))
		for i, r := range pending {
			names[i] = orSomeone(r.ByName) + " (" + r.Label + ")"
		}
		die("several pending requests match: %s — name one", strings.Join(names, ", "))
	}
	req := pending[0]
	priv := unlockVaultPriv(spaceHost(sp.sess), threadID, s)
	granted, err := e2ee.WrapThreadKey(priv, req.Pub)
	if err != nil {
		die("%v", err)
	}
	if err := sp.c.SendEvent(threadID, map[string]any{"type": "vault.grant", "aid": newID(), "rid": req.ID, "granted": granted}); err != nil {
		die("%v", err)
	}
	fmt.Fprintf(os.Stderr, "Granted — %s finishes on their side (`eleven vault finish`, or Finish setup in the app).\n", orSomeone(req.ByName))
}

// unlockVaultPriv opens the vault private key with this machine's keychain KEK
// (the Touch ID prompt) by trying it against every keychain wrap — which wrap
// is ours needs no bookkeeping, a wrong KEK simply fails AES-GCM auth.
func unlockVaultPriv(host, threadID string, s vault.State) string {
	if s.Keyring == nil {
		die("this vault isn't locked — nothing to unlock")
	}
	var keychainWraps []vault.Wrap
	for _, w := range s.Keyring.Wraps {
		if w.Kind == "keychain" {
			keychainWraps = append(keychainWraps, w)
		}
	}
	if len(keychainWraps) == 0 {
		die("no CLI keys are enrolled in this vault yet — `eleven vault enroll` to request one")
	}
	kek, err := vaultKEK(kekAccount(host, threadID), false)
	if err != nil {
		die("%v", err)
	}
	for _, w := range keychainWraps {
		if priv, err := openUnderKEK(kek, w.Wrapped); err == nil {
			return priv
		}
	}
	die("this machine's keychain key doesn't open any of the vault's CLI wraps — `eleven vault enroll` to request access from here")
	panic("unreachable")
}

// kekAccount names this vault's KEK in the keychain — per space host AND per
// thread, so two vaults never share a key, and an OFFLINE read of the same
// vault (same host + thread) finds the same key.
func kekAccount(host, threadID string) string {
	return host + "/" + threadID
}

// wrapUnderKEK/openUnderKEK carry a private key (pkcs8, base64url) under the
// keychain KEK as b64url(iv||ct) — the same wrap format the web's
// wrapVaultPriv/unwrapVaultPriv produce, so wraps are portable across ends.
func wrapUnderKEK(kek []byte, privB64 string) (string, error) {
	raw, err := e2ee.B64uDecode(privB64)
	if err != nil {
		return "", err
	}
	out, err := e2ee.EncryptBytes(kek, raw)
	if err != nil {
		return "", err
	}
	return e2ee.B64uEncode(out), nil
}

func openUnderKEK(kek []byte, wrappedB64 string) (string, error) {
	raw, err := e2ee.B64uDecode(wrappedB64)
	if err != nil {
		return "", err
	}
	pt, err := e2ee.DecryptBytes(kek, raw)
	if err != nil {
		return "", err
	}
	return e2ee.B64uEncode(pt), nil
}

// readSecretValue sources a `set` value without ever touching argv: a file,
// piped stdin, or a hidden double-prompt on a TTY.
func readSecretValue(name, fromFile string) string {
	if fromFile != "" {
		raw, err := os.ReadFile(fromFile)
		if err != nil {
			die("%v", err)
		}
		if !utf8.Valid(raw) {
			die("%s isn't UTF-8 text — binary values aren't supported yet (base64 it for now)", fromFile)
		}
		return string(raw)
	}
	if !term.IsTerminal(int(os.Stdin.Fd())) {
		raw, err := io.ReadAll(os.Stdin)
		if err != nil {
			die("%v", err)
		}
		// A pipe usually ends with the shell's newline; one is stripped so
		// `echo secret | eleven vault set x` stores exactly "secret".
		return strings.TrimSuffix(string(raw), "\n")
	}
	fmt.Fprintf(os.Stderr, "Value for %q (hidden): ", name)
	first, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		die("%v", err)
	}
	fmt.Fprint(os.Stderr, "Once more to confirm: ")
	second, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		die("%v", err)
	}
	if string(first) != string(second) {
		die("the two entries differ — nothing stored")
	}
	return string(first)
}

func orSomeone(name string) string {
	if name == "" {
		return "someone"
	}
	return name
}

// newID mints an entity/audit id — 128 random bits, like the web's
// crypto.randomUUID() (folds only ever compare ids, never parse them).
func newID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		die("%v", err)
	}
	return hex.EncodeToString(b)
}
