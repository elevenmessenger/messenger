// eleven is the Eleven Messenger command line: a full E2EE member in your
// terminal. Join a space with an invite link (or bring your existing identity
// over with an add-device link), then read and send messages from the shell —
// the private key lives in a local file and the server only ever sees
// ciphertext, exactly like every other device.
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
	sessionPath := fs.String("session", envOr("ELEVEN_SESSION", defaultSessionPath()),
		"identity file (env: ELEVEN_SESSION) — holds your private key; keep it safe")
	fs.Usage = usage(fs)
	_ = fs.Parse(os.Args[1:])
	args := fs.Args()
	if len(args) == 0 {
		fs.Usage()
		os.Exit(2)
	}

	switch args[0] {
	case "join":
		runJoin(*sessionPath, args[1:])
	case "chats":
		runChats(mustClient(*sessionPath))
	case "chat":
		runChat(mustClient(*sessionPath), strings.Join(args[1:], " "))
	case "send":
		runSend(mustClient(*sessionPath), args[1:])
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
		fmt.Fprint(os.Stderr, `usage: eleven [-session file] <command>

commands:
  join [--name you] [link]   join a space with an invite link (add-device links
                             sign this terminal in as you; prompts if no link given)
  chats                      list your chats
  chat [name]                open a chat and talk; newest chat when no name.
                             Type to send, Ctrl-C or Ctrl-D to leave
  send <name> [text]         send one message and exit (reads stdin without text)

`)
		fs.PrintDefaults()
	}
}

func defaultSessionPath() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return "eleven-session.json"
	}
	return filepath.Join(home, ".eleven", "session.json")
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

func mustClient(sessionPath string) *client.Client {
	sess, err := client.LoadSession(sessionPath)
	if err != nil {
		die("%v", err)
	}
	if sess == nil {
		die("no identity at %s — run `eleven join` with an invite link first", sessionPath)
	}
	if sess.Base == "" {
		die("%s has no server URL — re-join with `eleven join`", sessionPath)
	}
	c := &client.Client{Base: sess.Base, Session: sess}
	// A fresh member's name publish needs the instance key, granted only once
	// another member's device is online — keep retrying until it lands.
	if !sess.LabelPublished {
		if err := c.PublishLabel(); err == nil {
			sess.LabelPublished = true
			_ = sess.Save(sessionPath)
		}
	}
	return c
}

func runJoin(sessionPath string, args []string) {
	fs := flag.NewFlagSet("eleven join", flag.ExitOnError)
	name := fs.String("name", "", "your display name (prompts if the link doesn't carry one)")
	_ = fs.Parse(args)

	if existing, err := client.LoadSession(sessionPath); err != nil {
		die("%v", err)
	} else if existing != nil {
		die("already joined as %q (%s) — delete %s to start over", existing.Name, existing.Base, sessionPath)
	}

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
	if err := sess.Save(sessionPath); err != nil {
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
	fmt.Printf("Identity saved to %s — it holds your private key; keep it safe.\n", sessionPath)
	fmt.Println("\nTry: eleven chats")
}

func runChats(c *client.Client) {
	threads, err := c.Threads()
	if err != nil {
		die("%v", err)
	}
	if len(threads) == 0 {
		fmt.Println("No chats yet — they appear here once someone messages you or adds you to a group.")
		return
	}
	for _, t := range threads {
		name := displayName(t)
		preview := ""
		if t.LastText != "" {
			preview = t.LastName + ": " + firstLine(t.LastText)
		}
		fmt.Printf("%-24s %-6s %s  %s\n", clip(name, 24), t.Kind, relTime(t.LastAt), clip(preview, 60))
	}
}

func runChat(c *client.Client, needle string) {
	t := resolveThread(c, needle)
	name := displayName(t)

	history, err := c.History(t.ID, 25)
	if err != nil {
		die("%v", err)
	}
	fmt.Printf("── %s ── (type to send · Ctrl-C to leave)\n", name)
	for _, m := range history {
		printMessage(m)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c.OnMessage = func(m client.Message) {
		if m.ThreadID != t.ID || m.Echo {
			return // this terminal's own sends are already on screen as the typed line
		}
		printMessage(m) // Mine-but-not-Echo = sent from another of your devices → "you"
	}
	errc := make(chan error, 1)
	go func() { errc <- c.Run(ctx) }()

	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 64*1024), 64*1024)
	for in.Scan() {
		text := strings.TrimSpace(in.Text())
		if text == "" {
			continue
		}
		if err := c.Send(t.ID, text); err != nil {
			fmt.Fprintf(os.Stderr, "eleven: not sent: %v\n", err)
		}
	}
	cancel()
	<-errc
}

func runSend(c *client.Client, args []string) {
	if len(args) == 0 {
		die("usage: eleven send <chat> [text]  (reads stdin when text is omitted)")
	}
	t := resolveThread(c, args[0])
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
	if err := c.Send(t.ID, text); err != nil {
		die("%v", err)
	}
	fmt.Printf("Sent to %s.\n", displayName(t))
}

func readAllStdin() (string, error) {
	raw, err := io.ReadAll(os.Stdin)
	return string(raw), err
}

// resolveThread finds a chat by (case-insensitive) name substring; an empty
// needle picks the newest chat. Exact match beats substring; ambiguity lists
// the candidates instead of guessing.
func resolveThread(c *client.Client, needle string) client.Thread {
	threads, err := c.Threads()
	if err != nil {
		die("%v", err)
	}
	if len(threads) == 0 {
		die("no chats yet — someone needs to message you or add you to a group first")
	}
	needle = strings.ToLower(strings.TrimSpace(needle))
	if needle == "" {
		return threads[0] // server order: pinned, then most recent
	}
	var matches []client.Thread
	for _, t := range threads {
		n := strings.ToLower(displayName(t))
		if n == needle {
			return t
		}
		if strings.Contains(n, needle) || t.ID == needle {
			matches = append(matches, t)
		}
	}
	switch len(matches) {
	case 1:
		return matches[0]
	case 0:
		die("no chat matches %q — see `eleven chats`", needle)
	default:
		names := make([]string, len(matches))
		for i, t := range matches {
			names[i] = displayName(t)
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
