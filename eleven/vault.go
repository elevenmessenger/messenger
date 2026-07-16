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

	"lchat/internal/client"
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
	recovery := fs.Bool("recovery", false, "`get`: open via the recovery passphrase (any machine, no keychain) instead of Touch ID (#995/#996)")
	outFile := fs.String("o", "", "`get`: write the value to this file (mode 600) instead of stdout — the deploy/DR-safe form (#997)")
	fs.Usage = vaultUsage
	_ = fs.Parse(rest)
	rest = fs.Args()

	// Offline mode is deliberately read-only: writes belong on the live thread.
	if *dbPath != "" && verb != "list" && verb != "get" {
		die("only list and get work offline (-db) — %s needs the live space", verb)
	}
	opts := getOpts{recovery: *recovery, outFile: *outFile}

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
			die("usage: eleven vault get [-chat c] [-db f] [-recovery] [-o file] <name>")
		}
		if *dbPath != "" {
			host, tid, _, s := vaultOffline(spaces, *dbPath, *chat)
			vaultGet(host, tid, s, rest[0], opts)
			return
		}
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultGet(spaceHost(sp.sess), tid, foldVault(sp, tid), rest[0], opts)
	case "set":
		if len(rest) != 1 {
			die("usage: eleven vault set [-chat c] [-from-file f] <name>")
		}
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultSet(sp, tid, foldVault(sp, tid), rest[0], *fromFile)
	case "enroll":
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultEnroll(sp, tid, foldVault(sp, tid), *label, *recovery)
	case "give":
		who := strings.Join(rest, " ")
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultGive(sp, tid, foldVault(sp, tid), who)
	case "recovery-wrap":
		sp, tid, _ := vaultTarget(spaces, *chat)
		vaultRecoveryWrap(sp, tid, foldVault(sp, tid))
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
  get [-o f] [-recovery] <name>
                           print one value (a locked vault asks for Touch ID);
                           -o writes it to a mode-600 file instead of stdout;
                           -recovery opens via the passphrase (any machine)
  set [-from-file f] <name>
                           store/overwrite a value — hidden prompt, piped
                           stdin, or a file; on a locked vault it seals to the
                           vault key with no unlock needed
  enroll [-label s] [-recovery]
                           set up THIS machine's key from your handoff — the
                           vault key was sealed to you when the vault was locked
                           (or given to you); mints a Touch ID-guarded key. No
                           approval: being in the thread is the entitlement.
                           -recovery bootstraps from the recovery passphrase
                           instead (any machine, when you have no handoff yet).
  give <who>               give a thread member (who has no key yet) access —
                           seals the vault key to them (needs your Touch ID key)
  recovery-wrap            mint the vault's un-revokable recovery key: a
                           passphrase-wrapped copy of the vault key (escrow the
                           passphrase in 1Password) that opens on ANY machine

flags:
  -chat <needle>           target a group chat's shared Vault instead of your
                           personal one (substring match, like eleven chat)
  -db <file>               OFFLINE list/get from a raw instance DB — a copy of
                           /data/<host>.db or an S3 replica restore. No server
                           anywhere.
  -recovery                get: open sealed values with the recovery passphrase
                           instead of the keychain; enroll: bootstrap this
                           machine's key from it — both work on a fresh Mac, a
                           Linux box, or a CGO_ENABLED=0 build (no keychain).
  -o <file>                get: write the value to a mode-600 file, never
                           stdout — the deploy/DR-safe form (use this in any
                           logged or Claude-driven shell).

Your personal Vault is the default target. Bare "get" prints to stdout for
VAR="$(eleven vault get name)"; NEVER use that form in a logged/Claude shell —
use -o. Recovery + offline: eleven vault get -db <replica> -recovery -o f <name>.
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
		// Count durable holders separately from members still holding a handoff
		// (invited, not yet set up) — a `member` wrap can't open the vault yet.
		durable, pending := 0, 0
		for _, w := range s.Keyring.Wraps {
			if w.Kind == "member" {
				pending++
			} else {
				durable++
			}
		}
		keys := "1 key"
		if durable != 1 {
			keys = fmt.Sprintf("%d keys", durable)
		}
		lock = "LOCKED · " + keys
		if pending == 1 {
			lock += " · 1 invited, not yet set up"
		} else if pending > 1 {
			lock += fmt.Sprintf(" · %d invited, not yet set up", pending)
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
		for _, w := range s.Keyring.Wraps {
			if w.Kind == "member" {
				fmt.Fprintf(os.Stderr, "· %s was given access but hasn't set up a key yet\n", orSomeone(w.Label))
			}
		}
	}
}

// getOpts carries the `get` flags: recovery (open sealed items via the
// passphrase-derived recovery wrap instead of the keychain — any machine, #996)
// and outFile (write the value to a mode-600 file instead of stdout — the
// deploy/DR-safe form that keeps secrets out of shell history / a transcript,
// #997).
type getOpts struct {
	recovery bool
	outFile  string
}

func vaultGet(host, threadID string, s vault.State, name string, opts getOpts) {
	it := s.FindItem(name)
	if it == nil {
		die("no secret named %q — `eleven vault list` shows what's there", name)
	}
	value := it.Value
	if it.Sealed != "" {
		priv := ""
		if opts.recovery {
			priv = recoverVaultPriv(s) // passphrase, no keychain — works on any machine
		} else {
			priv = unlockVaultPriv(host, threadID, s) // Touch ID
		}
		var env struct {
			V string `json:"v"`
		}
		if err := e2ee.OpenSealed(it.Sealed, priv, &env); err != nil {
			die("%q won't open with this vault's key — it may have been sealed to an older one", name)
		}
		value = env.V
	}
	if opts.outFile != "" {
		// Root-only (0600), never stdout — safe under a Claude-driven or logged
		// shell, mirroring `sops -d`'s write-to-file. Overwrite deliberately.
		if err := writeSecretFile(opts.outFile, value); err != nil {
			die("%v", err)
		}
		fmt.Fprintf(os.Stderr, "Wrote %q to %s (mode 600).\n", name, opts.outFile)
		return
	}
	// The raw value on stdout (everything else rides stderr), newline-terminated
	// for the shell; $(…) substitution strips it. NEVER run this form in a
	// Claude-driven / logged shell — use -o (#997).
	if _, err := io.WriteString(os.Stdout, value); err != nil {
		die("%v", err)
	}
	if !strings.HasSuffix(value, "\n") {
		fmt.Println()
	}
}

// writeSecretFile writes a secret to path with mode 0600, forcing the perms even
// if the file pre-existed with looser ones.
func writeSecretFile(path, value string) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := f.Chmod(0o600); err != nil {
		return err
	}
	_, err = io.WriteString(f, value)
	return err
}

// recoverVaultPriv opens the vault private key via the passphrase-derived
// recovery wrap (#995) — the any-machine break-glass, no keychain, no biometric.
func recoverVaultPriv(s vault.State) string {
	if s.Keyring == nil {
		die("this vault isn't locked — nothing to recover")
	}
	var rec *vault.Wrap
	for i := range s.Keyring.Wraps {
		if s.Keyring.Wraps[i].Kind == "recovery" {
			rec = &s.Keyring.Wraps[i]
		}
	}
	if rec == nil {
		die("this vault has no recovery key — an operator mints one with `eleven vault recovery-wrap`")
	}
	priv, err := unwrapVaultPrivRecovery(rec.Wrapped, readPassphrase("Recovery passphrase"))
	if err != nil {
		die("that passphrase doesn't open the recovery key")
	}
	return priv
}

// vaultRecoveryWrap mints the vault's recovery key: unlock the vault key (Touch
// ID), wrap it under a high-entropy passphrase (PBKDF2), and enrol it as an
// un-revokable `recovery` wrap. The operator escrows the passphrase in
// 1Password — it's the vault's any-machine, sops-parity break-glass.
func vaultRecoveryWrap(sp *space, threadID string, s vault.State) {
	if s.Keyring == nil {
		die("this vault isn't locked yet — lock it (in the app) or enrol first")
	}
	for _, w := range s.Keyring.Wraps {
		if w.Kind == "recovery" {
			die("a recovery key is already enrolled — it's un-revokable, so there's nothing to replace")
		}
	}
	priv := unlockVaultPriv(spaceHost(sp.sess), threadID, s) // Touch ID → the vault key
	pass := readPassphraseConfirmed("New recovery passphrase (use a 1Password-generated one)")
	wrapped, err := wrapVaultPrivRecovery(priv, pass)
	if err != nil {
		die("%v", err)
	}
	err = sp.c.SendEvent(threadID, map[string]any{
		"type": "vault.enroll", "aid": newID(),
		"wrap": map[string]any{"id": newID(), "kind": "recovery", "label": "Recovery key (1Password)", "wrapped": wrapped},
	})
	if err != nil {
		die("%v", err)
	}
	fmt.Fprintln(os.Stderr, "Recovery key enrolled. Store the passphrase in 1Password — it opens this vault on ANY machine (no keychain, `-recovery`), and it can't be revoked.")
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

// vaultEnroll sets up THIS machine's key. The normal path: the vault key was
// sealed to my roster key when the vault was locked (or given to me), so I open
// that handoff with my session private key — no biometric, it's sealed to my
// identity — then re-wrap the vault key under this machine's Touch ID-guarded
// keychain KEK and enrol it. That drops my `member` handoff (the reducer keys
// the drop by uid). No approval: being in the thread is the entitlement. The
// -recovery path instead opens the vault key with the escrowed passphrase — the
// any-machine bootstrap for an operator who has no handoff (e.g. the locker
// setting up their own CLI, where no one else is enrolled yet to give one).
func vaultEnroll(sp *space, threadID string, s vault.State, label string, recovery bool) {
	if s.Keyring == nil {
		die("this vault isn't locked yet — lock it in the app first (the first key is a passkey ceremony)")
	}
	me, err := sp.c.Me()
	if err != nil {
		die("%v", err)
	}
	var handoff *vault.Wrap
	for i := range s.Keyring.Wraps {
		w := &s.Keyring.Wraps[i]
		if w.Kind == "keychain" && w.UID == me {
			die("this machine's identity already has a key here — `eleven vault get <name>` reads values")
		}
		if w.Kind == "member" && w.UID == me {
			handoff = w
		}
	}
	var vaultPriv string
	if recovery {
		vaultPriv = recoverVaultPriv(s) // the escrowed passphrase → the vault key, any machine
	} else {
		if handoff == nil {
			die("you don't have a handoff for this vault yet — ask someone already in to `eleven vault give %q` (or Give access in the app), or `eleven vault enroll -recovery` to bootstrap from the recovery passphrase", orSomeone(sp.sess.Name))
		}
		// Open the handoff with my session (roster) private key → the vault key.
		var env struct {
			K string `json:"k"`
		}
		if err := e2ee.OpenSealed(handoff.Wrapped, sp.sess.UserPriv, &env); err != nil || env.K == "" {
			die("couldn't open your vault key — ask someone in the vault to `give` you access again")
		}
		vaultPriv = env.K
	}
	// Integrity: the key must actually open this vault. If any value is sealed, it
	// has to decrypt — a mismatched/hostile handoff fails HERE, before it's
	// wrapped under the keychain. (The recovery wrap is already authenticated, so
	// this is belt-and-braces for that path.)
	for _, it := range s.Items {
		if it.Sealed != "" {
			var probe struct {
				V string `json:"v"`
			}
			if err := e2ee.OpenSealed(it.Sealed, vaultPriv, &probe); err != nil {
				die("that key doesn't match this vault — ask for access again")
			}
			break
		}
	}
	if label == "" {
		host, _ := os.Hostname()
		label = strings.TrimSpace(sp.sess.Name + " — CLI @ " + host)
	}
	kek, err := vaultKEK(kekAccount(spaceHost(sp.sess), threadID), true)
	if err != nil {
		die("%v", err)
	}
	wrapped, err := wrapUnderKEK(kek, vaultPriv)
	if err != nil {
		die("%v", err)
	}
	err = sp.c.SendEvent(threadID, map[string]any{
		"type": "vault.enroll", "aid": newID(),
		"wrap": map[string]any{"id": newID(), "kind": "keychain", "uid": me, "label": label, "wrapped": wrapped},
	})
	if err != nil {
		die("%v", err)
	}
	fmt.Fprintln(os.Stderr, "You're in — this machine now unlocks the vault with Touch ID (`eleven vault get <name>`).")
}

// vaultGive hands a thread member (who has no key yet) access: unlock the vault
// key with this machine's keychain (one Touch ID), then seal it to that member's
// roster key as a `member` handoff — which they turn into their own key with
// `eleven vault enroll` (or Set up your passkey in the app). An insider GIVING,
// never an outsider asking.
func vaultGive(sp *space, threadID string, s vault.State, who string) {
	if s.Keyring == nil {
		die("this vault isn't locked")
	}
	if strings.TrimSpace(who) == "" {
		die("who? — `eleven vault give <name>` names a thread member to give access to")
	}
	me, err := sp.c.Me()
	if err != nil {
		die("%v", err)
	}
	members, err := sp.c.Roster()
	if err != nil {
		die("%v", err)
	}
	held := map[string]bool{}
	for _, w := range s.Keyring.Wraps {
		if w.UID != "" {
			held[w.UID] = true
		}
	}
	needle := strings.ToLower(strings.TrimSpace(who))
	var match []client.RosterMember
	for _, m := range members {
		if m.UserID == me || m.IsAgent || m.PublicKey == "" || held[m.UserID] {
			continue // me, a bot, keyless, or already holding a key/handoff
		}
		if strings.Contains(strings.ToLower(m.Name), needle) {
			match = append(match, m)
		}
	}
	switch len(match) {
	case 0:
		die("no thread member without a key matches %q — `eleven vault list` shows who's in", who)
	case 1:
		// fall through
	default:
		names := make([]string, len(match))
		for i, m := range match {
			names[i] = orSomeone(m.Name)
		}
		die("several members match %q: %s — be more specific", who, strings.Join(names, ", "))
	}
	target := match[0]
	priv := unlockVaultPriv(spaceHost(sp.sess), threadID, s) // Touch ID → the vault key
	wrapped, err := e2ee.SealForPub(target.PublicKey, map[string]string{"k": priv})
	if err != nil {
		die("%v", err)
	}
	err = sp.c.SendEvent(threadID, map[string]any{
		"type": "vault.give", "aid": newID(),
		"wrap": map[string]any{"id": newID(), "kind": "member", "uid": target.UserID, "label": target.Name, "wrapped": wrapped},
	})
	if err != nil {
		die("%v", err)
	}
	fmt.Fprintf(os.Stderr, "%s can now set up their key (`eleven vault enroll`, or Set up your passkey in the app).\n", orSomeone(target.Name))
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

// readPassphrase reads one hidden passphrase (for opening a recovery wrap — a
// wrong one just fails the AES-GCM auth, so no confirm needed). Requires a TTY:
// the passphrase must never come from argv, a pipe, or anything a transcript
// could capture.
func readPassphrase(label string) string {
	if !term.IsTerminal(int(os.Stdin.Fd())) {
		die("%s must be typed at a terminal (never piped or in argv)", label)
	}
	fmt.Fprintf(os.Stderr, "%s (hidden): ", label)
	pass, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		die("%v", err)
	}
	if len(pass) == 0 {
		die("empty passphrase")
	}
	return string(pass)
}

// readPassphraseConfirmed reads a hidden passphrase twice (for MINTING a
// recovery wrap — a typo would escrow an unopenable key).
func readPassphraseConfirmed(label string) string {
	if !term.IsTerminal(int(os.Stdin.Fd())) {
		die("%s must be typed at a terminal (never piped or in argv)", label)
	}
	fmt.Fprintf(os.Stderr, "%s (hidden): ", label)
	first, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		die("%v", err)
	}
	if len(first) < 12 {
		die("use a longer, high-entropy passphrase (a 1Password-generated one) — this is the vault's break-glass")
	}
	fmt.Fprint(os.Stderr, "Once more to confirm: ")
	second, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		die("%v", err)
	}
	if string(first) != string(second) {
		die("the two entries differ — nothing enrolled")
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
