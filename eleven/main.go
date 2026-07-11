// eleven is the Eleven Messenger command line: a full E2EE member in your
// terminal. Sign in once with your passkey (`eleven signin`) to pull every
// space saved in your Eleven account, or join a single space with an invite
// link — either way the private keys live in local files and the servers only
// ever see ciphertext, exactly like every other device.
//
// A separate small binary (like push/ and home/), not an lchat subcommand:
// members install the client, operators install the server.
package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"lchat/internal/client"
)

func main() {
	fs := flag.NewFlagSet("eleven", flag.ExitOnError)
	sessionPath := fs.String("session", envOr("ELEVEN_SESSION", ""),
		"use ONE identity file instead of the ~/.eleven store (env: ELEVEN_SESSION)")
	dir := fs.String("dir", envOr("ELEVEN_DIR", defaultDir()),
		"the eleven store directory (env: ELEVEN_DIR)")
	fs.Usage = usage(fs)
	_ = fs.Parse(os.Args[1:])
	args := fs.Args()
	if len(args) == 0 {
		fs.Usage()
		os.Exit(2)
	}

	switch args[0] {
	case "signin":
		if *sessionPath != "" {
			die("signin fills the ~/.eleven store — drop the -session flag")
		}
		st, err := openStore(*dir)
		if err != nil {
			die("%v", err)
		}
		runSignin(st, args[1:])
	case "join":
		runJoin(*dir, *sessionPath, args[1:])
	case "spaces":
		runSpaces(mustSpaces(*dir, *sessionPath))
	case "chats":
		runChats(mustSpaces(*dir, *sessionPath))
	case "chat":
		runChat(mustSpaces(*dir, *sessionPath), strings.Join(args[1:], " "))
	case "send":
		runSend(mustSpaces(*dir, *sessionPath), args[1:])
	case "import":
		runImport(args[1:])
	case "help", "-h", "--help":
		fs.Usage()
	default:
		fmt.Fprintf(os.Stderr, "eleven: unknown command %q\n\n", args[0])
		fs.Usage()
		os.Exit(2)
	}
}

func usage(fs *flag.FlagSet) func() {
	return func() {
		fmt.Fprint(os.Stderr, `usage: eleven <command>

commands:
  signin [--paste] [--fresh]  sign in with your passkey (via your browser) and
                              pull every space saved in your Eleven account;
                              re-syncs silently once signed in
  join [--name you] [link]    join one space with an invite link (add-device
                              links sign this terminal in as you)
  spaces                      list the spaces this terminal is signed into
  chats                       list your chats
  chat [name]                 open a chat and talk; newest chat when no name.
                              Type to send, Ctrl-C or Ctrl-D to leave
  send <name> [text]          send one message and exit (reads stdin without text)
  import slack [export.zip]   migrate a Slack workspace into a fresh space:
                              every person becomes a real member with their
                              history, and gets a one-time sign-in link. Give
                              it an export ZIP, or just --slack-token to fetch
                              straight from Slack's API (docs/slack-import.md)

Chat names match by substring; prefix with a space to disambiguate
("family/kitchen"). Identities live in ~/.eleven — those files hold your
private keys; keep them safe.

`)
		fs.PrintDefaults()
	}
}

func defaultDir() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ".eleven"
	}
	return filepath.Join(home, ".eleven")
}

func envOr(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func die(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "eleven: "+format+"\n", args...)
	os.Exit(1)
}

// space is one signed-in space: its session plus a lazily-shared client.
type space struct {
	sess *client.Session
	c    *client.Client
}

// mustSpaces loads every identity this terminal holds: the explicit -session
// file when given (single-space mode), else the ~/.eleven store. Fresh
// members' name publish is retried here (it needs the instance key, granted
// asynchronously by another member's device).
func mustSpaces(dir, sessionPath string) []*space {
	if sessionPath != "" {
		sess, err := client.LoadSession(sessionPath)
		if err != nil {
			die("%v", err)
		}
		if sess == nil {
			die("no identity at %s — run `eleven join` or `eleven signin` first", sessionPath)
		}
		if sess.Base == "" {
			die("%s has no server URL — re-join with `eleven join`", sessionPath)
		}
		return []*space{newSpace(sess, sessionPath)}
	}
	st, err := openStore(dir)
	if err != nil {
		die("%v", err)
	}
	sessions, err := st.spaces()
	if err != nil {
		die("%v", err)
	}
	if len(sessions) == 0 {
		die("no spaces yet — `eleven signin` (passkey) or `eleven join` (invite link) first")
	}
	var out []*space
	for _, sess := range sessions {
		path, err := st.spacePath(sess)
		if err != nil {
			die("%v", err)
		}
		out = append(out, newSpace(sess, path))
	}
	return out
}

func newSpace(sess *client.Session, path string) *space {
	sp := &space{sess: sess, c: &client.Client{Base: sess.Base, Session: sess}}
	if !sess.LabelPublished {
		if err := sp.c.PublishLabel(); err == nil {
			sess.LabelPublished = true
			_ = sess.Save(path)
		}
	}
	return sp
}

func runJoin(dir, sessionPath string, args []string) {
	fs := flag.NewFlagSet("eleven join", flag.ExitOnError)
	name := fs.String("name", "", "your display name (prompts if the link doesn't carry one)")
	_ = fs.Parse(args)

	in := bufio.NewReader(os.Stdin)
	link := strings.TrimSpace(strings.Join(fs.Args(), " "))
	if link == "" {
		fmt.Fprint(os.Stderr, "Paste your invite link: ")
		line, err := in.ReadString('\n')
		if err != nil && strings.TrimSpace(line) == "" {
			die("no invite link given")
		}
		link = strings.TrimSpace(line)
	}
	inv, err := client.ParseInviteLink(link)
	if err != nil {
		die("%v", err)
	}

	// One identity per space per store: joining a space this terminal already
	// holds would orphan the existing keys.
	var st *store
	if sessionPath == "" {
		if st, err = openStore(dir); err != nil {
			die("%v", err)
		}
		existing, err := st.spaces()
		if err != nil {
			die("%v", err)
		}
		for _, e := range existing {
			if e.Base == inv.Base {
				die("already signed into %s (as %q) — `eleven chat` to use it", inv.Base, e.Name)
			}
		}
	} else if existing, err := client.LoadSession(sessionPath); err != nil {
		die("%v", err)
	} else if existing != nil {
		die("already joined as %q (%s) — delete %s to start over", existing.Name, existing.Base, sessionPath)
	}

	who := strings.TrimSpace(*name)
	if who == "" {
		who = inv.Name // the inviter's suggestion rides in the link fragment
	}
	if who == "" {
		fmt.Fprint(os.Stderr, "Your name: ")
		line, _ := in.ReadString('\n')
		who = strings.TrimSpace(line)
		if who == "" {
			die("a name is needed — it's how your messages are signed")
		}
	}

	sess, res, err := client.Join(inv.Base, inv.T, who)
	if err != nil {
		die("%v", err)
	}
	c := &client.Client{Base: sess.Base, Session: sess}
	if res.AddDevice {
		// An existing member's devices already share a roster name; nothing to publish.
		sess.LabelPublished = true
	} else if c.PublishLabel() == nil {
		// Best-effort: a fresh member's name reaches the roster only once another
		// member's device grants the instance key; retried on later runs.
		sess.LabelPublished = true
	}
	saveTo := sessionPath
	if st != nil {
		if err := st.saveSpace(sess); err != nil {
			die("%v", err)
		}
		saveTo, _ = st.spacePath(sess)
	} else if err := sess.Save(sessionPath); err != nil {
		die("%v", err)
	}
	if res.AddDevice {
		fmt.Printf("Signed in as %s on %s — this terminal is now one of your devices.\n", sess.Name, sess.Base)
	} else {
		fmt.Printf("Joined %s as %s.\n", sess.Base, sess.Name)
		if !sess.LabelPublished {
			fmt.Println("(Your name will appear in the member list once another member is online; your messages carry it already.)")
		}
	}
	fmt.Printf("Identity saved to %s — it holds your private key; keep it safe.\n", saveTo)
	fmt.Println("\nTry: eleven chats")
}

func runSpaces(spaces []*space) {
	for _, sp := range spaces {
		star := " "
		if sp.sess.Starred {
			star = "★"
		}
		fmt.Printf("%s %-28s %s (as %s)\n", star, clip(spaceLabel(sp.sess), 28), spaceHost(sp.sess), sp.sess.Name)
	}
}

// spaceThread pairs a thread with the space it lives in.
type spaceThread struct {
	sp *space
	t  client.Thread
}

func allThreads(spaces []*space) []spaceThread {
	var out []spaceThread
	for _, sp := range spaces {
		threads, err := sp.c.Threads()
		if err != nil {
			fmt.Fprintf(os.Stderr, "eleven: %s: %v\n", spaceHost(sp.sess), err)
			continue
		}
		for _, t := range threads {
			out = append(out, spaceThread{sp: sp, t: t})
		}
	}
	return out
}

func runChats(spaces []*space) {
	printed := 0
	for _, sp := range spaces {
		threads, err := sp.c.Threads()
		if err != nil {
			fmt.Fprintf(os.Stderr, "eleven: %s: %v\n", spaceHost(sp.sess), err)
			continue
		}
		if len(spaces) > 1 {
			fmt.Printf("— %s (%s)\n", spaceLabel(sp.sess), spaceHost(sp.sess))
		}
		for _, t := range threads {
			name := displayName(t)
			preview := ""
			if t.LastText != "" {
				preview = t.LastName + ": " + firstLine(t.LastText)
			}
			fmt.Printf("%-24s %-6s %s  %s\n", clip(name, 24), t.Kind, relTime(t.LastAt), clip(preview, 60))
			printed++
		}
	}
	if printed == 0 {
		fmt.Println("No chats yet — they appear here once someone messages you or adds you to a group.")
	}
}

func runChat(spaces []*space, needle string) {
	st := resolveThread(spaces, needle)
	sp, t := st.sp, st.t
	name := displayName(t)

	history, err := sp.c.History(t.ID, 25)
	if err != nil {
		die("%v", err)
	}
	if len(spaces) > 1 {
		fmt.Printf("── %s · %s ── (type to send · Ctrl-C to leave)\n", name, spaceLabel(sp.sess))
	} else {
		fmt.Printf("── %s ── (type to send · Ctrl-C to leave)\n", name)
	}
	for _, m := range history {
		printMessage(m)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sp.c.OnMessage = func(m client.Message) {
		if m.ThreadID != t.ID || m.Echo {
			return // this terminal's own sends are already on screen as the typed line
		}
		printMessage(m) // Mine-but-not-Echo = sent from another of your devices → "you"
	}
	errc := make(chan error, 1)
	go func() { errc <- sp.c.Run(ctx) }()

	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 64*1024), 64*1024)
	for in.Scan() {
		text := strings.TrimSpace(in.Text())
		if text == "" {
			continue
		}
		if err := sp.c.Send(t.ID, text); err != nil {
			fmt.Fprintf(os.Stderr, "eleven: not sent: %v\n", err)
		}
	}
	cancel()
	<-errc
}

func runSend(spaces []*space, args []string) {
	if len(args) == 0 {
		die("usage: eleven send <chat> [text]  (reads stdin when text is omitted)")
	}
	st := resolveThread(spaces, args[0])
	text := strings.TrimSpace(strings.Join(args[1:], " "))
	if text == "" {
		raw, err := readAllStdin()
		if err != nil {
			die("%v", err)
		}
		text = strings.TrimSpace(raw)
	}
	if text == "" {
		die("nothing to send")
	}
	if err := st.sp.c.Send(st.t.ID, text); err != nil {
		die("%v", err)
	}
	fmt.Printf("Sent to %s.\n", displayName(st.t))
}

func readAllStdin() (string, error) {
	raw, err := io.ReadAll(os.Stdin)
	return string(raw), err
}

// resolveThread finds a chat by (case-insensitive) name substring across every
// space; "space/name" scopes to one space first. An empty needle picks the
// most recently active chat overall. Exact match beats substring; ambiguity
// lists the candidates instead of guessing.
func resolveThread(spaces []*space, needle string) spaceThread {
	needle = strings.ToLower(strings.TrimSpace(needle))
	if i := strings.Index(needle, "/"); i >= 0 {
		spaceNeedle, rest := needle[:i], needle[i+1:]
		var scoped []*space
		for _, sp := range spaces {
			if matchesSpace(sp.sess, spaceNeedle) {
				scoped = append(scoped, sp)
			}
		}
		if len(scoped) == 0 {
			die("no space matches %q — see `eleven spaces`", spaceNeedle)
		}
		spaces, needle = scoped, rest
	}
	all := allThreads(spaces)
	if len(all) == 0 {
		die("no chats yet — someone needs to message you or add you to a group first")
	}
	if needle == "" {
		newest := all[0]
		for _, st := range all[1:] {
			if st.t.LastAt > newest.t.LastAt {
				newest = st
			}
		}
		return newest
	}
	var exact, partial []spaceThread
	for _, st := range all {
		n := strings.ToLower(displayName(st.t))
		if n == needle {
			exact = append(exact, st)
		} else if strings.Contains(n, needle) || st.t.ID == needle {
			partial = append(partial, st)
		}
	}
	if len(exact) == 1 {
		return exact[0]
	}
	matches := append(exact, partial...)
	switch len(matches) {
	case 1:
		return matches[0]
	case 0:
		die("no chat matches %q — see `eleven chats`", needle)
	default:
		names := make([]string, len(matches))
		for i, st := range matches {
			names[i] = spaceHost(st.sp.sess) + "/" + displayName(st.t)
		}
		die("%q matches several chats: %s", needle, strings.Join(names, ", "))
	}
	panic("unreachable")
}

func displayName(t client.Thread) string {
	if t.Name != "" {
		return t.Name
	}
	switch t.Kind {
	case "self":
		return "Notes to self"
	case "dm":
		return "Direct message" // partner's name not decryptable (yet)
	default:
		return "Group"
	}
}

func printMessage(m client.Message) {
	when := ""
	if m.Ts > 0 {
		when = time.UnixMilli(m.Ts).Local().Format("15:04") + " "
	}
	who := m.Name
	if m.Mine {
		who = "you"
	}
	if m.Action {
		fmt.Printf("%s· %s %s\n", when, who, firstLineKeep(m.Text))
		return
	}
	suffix := ""
	if m.Actions > 0 {
		suffix = fmt.Sprintf("  [%d button(s) — tap them in the app]", m.Actions)
	}
	fmt.Printf("%s%s: %s%s\n", when, who, m.Text, suffix)
}

func firstLine(s string) string {
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		return s[:i] + " …"
	}
	return s
}

// firstLineKeep collapses newlines without adding an ellipsis (action lines
// are short status text).
func firstLineKeep(s string) string {
	return strings.ReplaceAll(s, "\n", " ")
}

func clip(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

func relTime(sec int64) string {
	if sec == 0 {
		return "      —"
	}
	d := time.Since(time.Unix(sec, 0))
	switch {
	case d < time.Minute:
		return "    now"
	case d < time.Hour:
		return fmt.Sprintf("%5dm ", int(d.Minutes()))
	case d < 24*time.Hour:
		return fmt.Sprintf("%5dh ", int(d.Hours()))
	default:
		return fmt.Sprintf("%5dd ", int(d.Hours()/24))
	}
}
