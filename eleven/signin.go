package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"lchat/internal/client"
	"lchat/internal/e2ee"
)

const defaultHomeURL = "https://home.elevenmessenger.com"

// runSignin pulls the member's saved spaces from their passkey-protected home
// backup. The passkey ceremony can't run in a terminal, so the browser does it
// (home's restore page, CLI-handoff mode): we mint an ephemeral keypair +
// nonce, the page unlocks the vault and seals the home session to that key,
// and it comes back either by loopback redirect or as a pasted code. With a
// home session already on disk this is just a silent re-sync.
func runSignin(st *store, args []string) {
	fs := flag.NewFlagSet("eleven signin", flag.ExitOnError)
	home := fs.String("home", envOr("ELEVEN_HOME", defaultHomeURL), "home server URL (env: ELEVEN_HOME)")
	paste := fs.Bool("paste", false, "no local browser (e.g. SSH): print the link, paste the code back")
	fresh := fs.Bool("fresh", false, "run the passkey ceremony even if a home sign-in is saved")
	_ = fs.Parse(args)

	if !*fresh {
		if hs, err := st.homeSession(); err != nil {
			die("%v", err)
		} else if hs != nil {
			vault, err := client.FetchVault(hs)
			if err == nil {
				applyVault(st, vault)
				return
			}
			if err != client.ErrHomeAuth {
				die("%v", err)
			}
			fmt.Fprintln(os.Stderr, "Saved home sign-in has expired — running a fresh sign-in.")
		}
	}

	kp, err := e2ee.GenerateUserKeypair()
	if err != nil {
		die("%v", err)
	}
	nonce, err := e2ee.RandomSecret()
	if err != nil {
		die("%v", err)
	}

	var back string
	if *paste {
		back = signinPaste(*home, nonce, kp.PublicKey)
	} else {
		back = signinLoopback(*home, nonce, kp.PublicKey)
	}
	hs, err := client.OpenHandoff(back, nonce, kp.PrivateKey)
	if err != nil {
		die("%v", err)
	}
	hs.Base = strings.TrimRight(*home, "/")
	if err := st.saveHomeSession(hs); err != nil {
		die("%v", err)
	}
	vault, err := client.FetchVault(hs)
	if err != nil {
		die("%v", err)
	}
	applyVault(st, vault)
	fmt.Printf("Home sign-in saved to %s — `eleven signin` re-syncs without the browser now.\n", st.homePath())
}

// restoreURL builds the handoff link: the payload rides in the #fragment, so
// it never reaches the home server.
func restoreURL(home, nonce, ephPub string, port int) string {
	p := map[string]any{"cli": 1, "nonce": nonce, "ephPub": ephPub}
	if port != 0 {
		p["port"] = port
	}
	raw, _ := json.Marshal(p)
	return strings.TrimRight(home, "/") + "/restore#" + e2ee.B64uEncode(raw)
}

func signinPaste(home, nonce, ephPub string) string {
	fmt.Printf("Open this link in a browser that has your Eleven passkey:\n\n  %s\n\n", restoreURL(home, nonce, ephPub, 0))
	fmt.Print("It will show a code once you've signed in. Paste it here:\n> ")
	in := bufio.NewReader(os.Stdin)
	line, _ := in.ReadString('\n')
	code := strings.TrimSpace(line)
	if code == "" {
		die("no code pasted")
	}
	return code
}

// loopback is the local callback listener a browser handoff redirects to:
// http://127.0.0.1:<port>/cb?d=<sealed session>. First ?d= wins; everything
// else (favicon probes etc.) 404s quietly.
type loopback struct {
	port int
	got  chan string
	srv  *http.Server
}

func startLoopback() (*loopback, error) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	lb := &loopback{port: ln.Addr().(*net.TCPAddr).Port, got: make(chan string, 1)}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /cb", func(w http.ResponseWriter, r *http.Request) {
		d := r.URL.Query().Get("d")
		if d == "" {
			http.Error(w, "missing code", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprint(w, `<!doctype html><meta charset="utf-8"><title>eleven</title>`+
			`<body style="font-family:system-ui;display:grid;place-items:center;height:100vh;margin:0">`+
			`<p style="font-size:18px">Signed in. Back to your terminal ✔</p></body>`)
		select {
		case lb.got <- d:
		default: // a second hit after success — already handled
		}
	})
	lb.srv = &http.Server{Handler: mux}
	go lb.srv.Serve(ln)
	return lb, nil
}

func (lb *loopback) close() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	lb.srv.Shutdown(ctx)
}

func signinLoopback(home, nonce, ephPub string) string {
	lb, err := startLoopback()
	if err != nil {
		die("can't open a local port for the browser to call back on (%v) — try --paste", err)
	}
	defer lb.close()

	url := restoreURL(home, nonce, ephPub, lb.port)
	fmt.Printf("Opening your browser to sign in with your passkey…\n\n  %s\n\n(If the browser is on another machine, Ctrl-C and rerun with --paste.)\n", url)
	openBrowser(url)

	select {
	case d := <-lb.got:
		return d
	case <-time.After(5 * time.Minute):
		die("timed out waiting for the browser — rerun, or use --paste")
	}
	panic("unreachable")
}

func openBrowser(url string) {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", url)
	case "linux":
		cmd = exec.Command("xdg-open", url)
	default:
		return // the URL is printed; opening by hand works everywhere
	}
	_ = cmd.Start()
}

// applyVault writes every restorable space from the backup into the store.
func applyVault(st *store, vault *client.Vault) {
	var saved, archived, bare int
	for _, s := range vault.Servers {
		if s.Archived {
			archived++
			continue
		}
		sess := s.Session()
		if sess == nil {
			bare++ // saved by URL alone — nothing to sign in with
			continue
		}
		if err := st.saveSpace(sess); err != nil {
			die("%v", err)
		}
		star := ""
		if sess.Starred {
			star = " ★"
		}
		fmt.Printf("  ✓ %s (%s)%s\n", spaceLabel(sess), spaceHost(sess), star)
		saved++
	}
	switch {
	case saved == 0 && len(vault.Servers) == 0:
		fmt.Println("Signed in, but your Eleven account has no saved spaces yet — save one from the app first.")
	case saved == 0:
		fmt.Println("Signed in, but none of your saved spaces carry sign-in keys this terminal can use.")
	default:
		fmt.Printf("Signed into %d space(s).", saved)
		if archived > 0 {
			fmt.Printf(" (%d archived space(s) skipped.)", archived)
		}
		if bare > 0 {
			fmt.Printf(" (%d bookmark-only entr(y/ies) skipped.)", bare)
		}
		fmt.Println("\n\nTry: eleven chats")
	}
}
