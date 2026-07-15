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

// cbPage is the browser's last stop in the sign-in handoff. It's served from
// 127.0.0.1 so it can't share home's stylesheet — instead it inlines the home
// ceremony card's exact tokens (home/web/static/home.css) so the flow's final
// screen still reads as the same product: same card, same sealed green check,
// same "all done" copy as the app handoff. The tile glyph is a terminal
// prompt, because that's what the card is naming.
const cbPage = `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Signed in</title>
<style>
:root{color-scheme:light dark;
--bg:light-dark(#f6f7fb,#15171c);--panel:light-dark(#ffffff,#1d2026);
--ink:light-dark(#1c2333,#e7e9f0);--muted:light-dark(#5a6170,#9aa1b3);
--border:light-dark(#e7e9f0,rgba(255,255,255,.10));--accent:light-dark(#5666f0,#7d8bff);
--ok:light-dark(#237a41,#58b97e);--shadow:light-dark(rgba(20,30,80,.10),rgba(0,0,0,.55))}
body{margin:0;min-height:100svh;padding:24px 16px;display:grid;place-items:center;
font:16px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;
background:var(--bg);color:var(--ink)}
.card{background:var(--panel);border:1px solid var(--border);border-radius:24px;
padding:28px;width:100%;max-width:420px;box-shadow:0 12px 40px var(--shadow);text-align:center}
.tile{position:relative;width:72px;height:72px;margin:0 auto 10px}
.glyph{width:72px;height:72px;border-radius:18px;display:grid;place-items:center;
background:color-mix(in srgb,var(--accent) 14%,var(--panel));color:var(--accent)}
.glyph svg{width:34px;height:34px}
.badge{position:absolute;right:-8px;bottom:-8px;width:30px;height:30px;border-radius:50%;
display:grid;place-items:center;background:var(--ok);color:#fff;border:3px solid var(--panel)}
.badge svg{width:15px;height:15px}
.name{font-weight:700;font-size:18px}
h1{margin:14px 0 6px;font-size:22px}
.sub{margin:0;color:var(--muted);font-size:15px}
</style></head><body>
<main class="card">
<div class="tile" aria-hidden="true">
<div class="glyph"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m4 6 6 6-6 6"/><path d="M13 18h7"/></svg></div>
<div class="badge"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"/></svg></div>
</div>
<div class="name">your terminal</div>
<h1>You&rsquo;re all done</h1>
<p class="sub">You&rsquo;re signed in &mdash; head back to your terminal.
You can close this window now.</p>
</main></body></html>`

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
		fmt.Fprint(w, cbPage)
		select {
		case lb.got <- d:
		default: // a second hit after success — already handled
		}
	})
	// Loopback-only and torn down after one hit, but cap header reads anyway —
	// same posture as every other listener (main.go).
	lb.srv = &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}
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
