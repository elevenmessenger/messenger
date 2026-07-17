package main

// 🤖 Cross-team support without content access — the spike behind
// docs/experiment-evaluation.html § Case study. Three mechanisms:
//
//   1. The consent grant: the vendor holds a support keypair (`jelly support
//      keygen`); a member's BROWSER re-seals one conversation's messages to
//      the support public key and posts the bundle here. The server stores it
//      as opaquely as everything else; the expiry lives inside the sealed
//      bundle (so the server can't extend a grant); the grant and any
//      revocation land in the team's activity trail. Support reads it with
//      `jelly support open` — and can prove it saw exactly that thread.
//   2. The welcome conversation: at team setup, a mail from the vendor's
//      support address is ingested through the REAL pipeline, so "talk to us"
//      is an ordinary conversation and replies land in the vendor's own Jelly.
//   3. The structural fleet console: `jelly support status` walks /data/*.db
//      read-only and reports operational state — counts, activity, config
//      presence — never content. The metadata tier of the Rails admin panel.

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const maxShareTTL = int64(30 * 24 * 60 * 60 * 1000) // grants cap out at 30 days

// ---- the share grant: server surface -----------------------------------------

func (s *Server) handleSupportShareCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	if s.getConfig("support_pub") == "" {
		http.Error(w, "support sharing is not configured for this team", http.StatusBadRequest)
		return
	}
	var req struct {
		Sealed    string `json:"sealed"`
		ExpiresAt int64  `json:"expires_at"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	convID := pathID(r)
	if !s.conversationExists(convID) {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	at := now()
	if req.Sealed == "" {
		http.Error(w, "missing sealed bundle", http.StatusBadRequest)
		return
	}
	if req.ExpiresAt <= at || req.ExpiresAt > at+maxShareTTL {
		http.Error(w, "expiry must be in the future (max 30 days)", http.StatusBadRequest)
		return
	}
	res, err := s.db.Exec(`INSERT INTO support_shares(conversation_id,member_id,sealed,created_at,expires_at)
		VALUES(?,?,?,?,?)`, convID, m.ID, req.Sealed, at, req.ExpiresAt)
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	id, _ := res.LastInsertId()
	meta, _ := json.Marshal(map[string]int64{"share_id": id, "expires_at": req.ExpiresAt})
	s.logActivity(convID, "shared_with_support", m.ID, id, string(meta), at)
	s.bumpConv(convID)
	writeJSON(w, map[string]int64{"id": id})
}

func (s *Server) handleSupportSharesList(w http.ResponseWriter, r *http.Request, m *Member) {
	type shareRow struct {
		ID        int64 `json:"id"`
		MemberID  int64 `json:"member_id"`
		CreatedAt int64 `json:"created_at"`
		ExpiresAt int64 `json:"expires_at"`
		Expired   bool  `json:"expired"`
	}
	out := []shareRow{}
	rows, _ := s.db.Query(`SELECT id,member_id,created_at,expires_at FROM support_shares
		WHERE conversation_id=? ORDER BY id DESC`, pathID(r))
	if rows != nil {
		at := now()
		for rows.Next() {
			var sr shareRow
			rows.Scan(&sr.ID, &sr.MemberID, &sr.CreatedAt, &sr.ExpiresAt)
			sr.Expired = sr.ExpiresAt <= at
			out = append(out, sr)
		}
		rows.Close()
	}
	writeJSON(w, map[string]any{"shares": out})
}

// handleSupportShareRevoke deletes the stored bundle. Best-effort by nature —
// support may already have read it — but from revocation on, the fleet
// tooling has nothing left to open, and the trail says so.
func (s *Server) handleSupportShareRevoke(w http.ResponseWriter, r *http.Request, m *Member) {
	id := pathID(r)
	var convID int64
	if err := s.db.QueryRow(`SELECT conversation_id FROM support_shares WHERE id=?`, id).Scan(&convID); err != nil {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	s.db.Exec(`DELETE FROM support_shares WHERE id=?`, id)
	s.logActivity(convID, "support_share_revoked", m.ID, id, "", now())
	s.bumpConv(convID)
	writeJSON(w, map[string]bool{"ok": true})
}

// ---- the welcome conversation --------------------------------------------------

// ingestWelcome runs once, right after /setup stores the team public key (the
// earliest moment anything can be sealed). The vendor is just a correspondent:
// the welcome flows through the real pipeline, threads like any conversation,
// and a reply goes to the vendor's own Jelly team over plain email.
func (s *Server) ingestWelcome() {
	if s.getConfig("welcome_sent") == "1" || s.teamPub() == "" {
		return
	}
	from := firstNonEmpty(s.getConfig("support_from"), "support@letsjelly.com")
	teamName := s.teamName()
	body := fmt.Sprintf(`<p>Welcome to Jelly, %s! 🎉</p>
<p>This is a real conversation in your inbox — reply to it and your message lands with
our team the same way your customers' mail lands with yours.</p>
<p>A note on privacy, because it's the point: everything stored here is sealed to your
team's key. We can't read your mail — not this conversation's replies once they leave
our inbox, not anything. If you ever want us to look at a specific conversation, use
“Share with support” on that conversation; you'll see the grant (and can revoke it) in
its activity trail.</p>`, teamName)
	s.ingestInbound(&inboundEmail{
		MessageID: randomToken() + "@letsjelly.com",
		From:      emailAddr{Email: from, Name: "Jelly Support"},
		To:        []emailAddr{{Email: "hello@" + firstNonEmpty(s.baseHost, "your-team")}},
		Subject:   "Welcome to Jelly 👋",
		HTML:      body,
		Date:      time.Now(),
	})
	s.setConfig("welcome_sent", "1")
}

// ---- the vendor-side CLI --------------------------------------------------------

func runSupport(args []string) {
	if len(args) == 0 {
		fmt.Println(`jelly support — vendor tooling that never reads team content

  jelly support keygen  [--out support.key]        mint the vendor support keypair
  jelly support status  [--data-dir /data]         structural fleet console (read-only)
  jelly support shares  --db /data/<host>.db       list share grants in one team
  jelly support open    --db <db> --share <id> --key support.key
                                                   decrypt one granted conversation`)
		return
	}
	switch args[0] {
	case "keygen":
		runSupportKeygen(args[1:])
	case "status":
		runSupportStatus(args[1:])
	case "shares":
		runSupportShares(args[1:])
	case "open":
		runSupportOpen(args[1:])
	default:
		fmt.Fprintf(os.Stderr, "unknown support subcommand %q\n", args[0])
		os.Exit(1)
	}
}

func runSupportKeygen(args []string) {
	fset := flag.NewFlagSet("support keygen", flag.ExitOnError)
	out := fset.String("out", "support.key", "file for the private key (PKCS#8 DER, 0600)")
	fset.Parse(args)
	pub, priv, err := newTeamKeypair()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := os.WriteFile(*out, priv, 0o600); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Printf(`support keypair minted

  private key: %s (0600 — this is the vendor's crown-jewel support credential)
  public key:  %s

Give teams the PUBLIC key (jelly add-team --support-pub …, or config key
support_pub). Members' browsers seal share grants to it; only the private
key above opens them.
`, *out, pub)
}

// teamStatus is one row of the structural console — everything here is
// operational metadata; no sealed column is ever selected.
type teamStatus struct {
	DB            string
	Team          string
	Host          string
	Members       int
	Conversations int
	Open          int
	Messages      int
	LastMessageAt int64
	PendingInvite int
	Shares        int
}

func supportStatus(dataDir string) ([]teamStatus, error) {
	paths, err := filepath.Glob(filepath.Join(dataDir, "*.db"))
	if err != nil {
		return nil, err
	}
	sort.Strings(paths)
	var out []teamStatus
	for _, p := range paths {
		if strings.HasSuffix(p, "registry.db") {
			continue
		}
		db, err := openDBBare(p)
		if err != nil {
			continue
		}
		st := teamStatus{DB: filepath.Base(p)}
		row := func(dest *int, q string) { db.QueryRow(q).Scan(dest) }
		if err := db.QueryRow(`SELECT value FROM config WHERE key='team_name'`).Scan(&st.Team); err != nil {
			db.Close()
			continue // not a jelly team database
		}
		db.QueryRow(`SELECT value FROM config WHERE key='host'`).Scan(&st.Host)
		row(&st.Members, `SELECT COUNT(*) FROM members WHERE active=1`)
		row(&st.Conversations, `SELECT COUNT(*) FROM conversations`)
		row(&st.Open, `SELECT COUNT(*) FROM conversations WHERE status='open'`)
		row(&st.Messages, `SELECT COUNT(*) FROM messages`)
		row(&st.PendingInvite, `SELECT COUNT(*) FROM invites WHERE claimed_at IS NULL`)
		row(&st.Shares, `SELECT COUNT(*) FROM support_shares WHERE expires_at>`+strconv.FormatInt(now(), 10))
		db.QueryRow(`SELECT COALESCE(MAX(last_message_at),0) FROM conversations`).Scan(&st.LastMessageAt)
		out = append(out, st)
		db.Close()
	}
	return out, nil
}

func runSupportStatus(args []string) {
	fset := flag.NewFlagSet("support status", flag.ExitOnError)
	dataDir := fset.String("data-dir", envOr("JELLY_DATA_DIR", "/data"), "per-team data directory")
	fset.Parse(args)
	rows, err := supportStatus(*dataDir)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Printf("%-28s %-24s %7s %6s %6s %7s %8s %7s %s\n",
		"TEAM", "HOST", "MEMBERS", "CONVS", "OPEN", "MSGS", "INVITES", "SHARES", "LAST MAIL")
	for _, st := range rows {
		last := "—"
		if st.LastMessageAt > 0 {
			last = time.UnixMilli(st.LastMessageAt).Format("2006-01-02 15:04")
		}
		fmt.Printf("%-28s %-24s %7d %6d %6d %7d %8d %7d %s\n",
			st.Team, st.Host, st.Members, st.Conversations, st.Open, st.Messages,
			st.PendingInvite, st.Shares, last)
	}
	fmt.Printf("\n%d teams. Structural data only — content is sealed and stays that way.\n", len(rows))
}

func runSupportShares(args []string) {
	fset := flag.NewFlagSet("support shares", flag.ExitOnError)
	dbPath := fset.String("db", "", "team database")
	fset.Parse(args)
	if *dbPath == "" {
		fmt.Fprintln(os.Stderr, "jelly support shares --db /data/<host>.db")
		os.Exit(1)
	}
	db, err := openDBBare(*dbPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	defer db.Close()
	rows, err := db.Query(`SELECT id, conversation_id, member_id, created_at, expires_at FROM support_shares ORDER BY id`)
	if err != nil {
		fmt.Fprintln(os.Stderr, "no support_shares table — not a jelly team database?")
		os.Exit(1)
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var id, convID, memberID, createdAt, expiresAt int64
		rows.Scan(&id, &convID, &memberID, &createdAt, &expiresAt)
		state := "live"
		if expiresAt <= now() {
			state = "expired"
		}
		fmt.Printf("share %d  conversation %d  granted by member %d  %s  expires %s (%s)\n",
			id, convID, memberID,
			time.UnixMilli(createdAt).Format("2006-01-02 15:04"),
			time.UnixMilli(expiresAt).Format("2006-01-02 15:04"), state)
		n++
	}
	if n == 0 {
		fmt.Println("no share grants — this team has shown support nothing")
	}
}

// supportBundle is the contract with app.js's share modal — what a member's
// browser seals to the support key. The exp INSIDE the seal is authoritative.
type supportBundle struct {
	V              int    `json:"v"`
	Team           string `json:"team"`
	ConversationID int64  `json:"conversation_id"`
	SharedBy       struct {
		Name  string `json:"name"`
		Email string `json:"email"`
	} `json:"shared_by"`
	Exp      int64  `json:"exp"`
	Subject  string `json:"subject"`
	Note     string `json:"note,omitempty"`
	Messages []struct {
		Inbound bool   `json:"inbound"`
		Who     string `json:"who"`
		At      int64  `json:"at"`
		Text    string `json:"text,omitempty"`
		HTML    string `json:"html,omitempty"`
	} `json:"messages"`
}

func runSupportOpen(args []string) {
	fset := flag.NewFlagSet("support open", flag.ExitOnError)
	dbPath := fset.String("db", "", "team database")
	shareID := fset.Int64("share", 0, "share grant id (see: jelly support shares)")
	keyPath := fset.String("key", "support.key", "the vendor support private key")
	fset.Parse(args)
	if *dbPath == "" || *shareID == 0 {
		fmt.Fprintln(os.Stderr, "jelly support open --db /data/<host>.db --share <id> [--key support.key]")
		os.Exit(1)
	}
	priv, err := os.ReadFile(*keyPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	db, err := openDBBare(*dbPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	defer db.Close()
	var sealed string
	if err := db.QueryRow(`SELECT sealed FROM support_shares WHERE id=?`, *shareID).Scan(&sealed); err != nil {
		fmt.Fprintln(os.Stderr, "share not found (revoked, expired-and-swept, or never granted)")
		os.Exit(1)
	}
	pt, err := openSealed(priv, sealed)
	if err != nil {
		fmt.Fprintln(os.Stderr, "cannot open: bundle was not sealed to this support key")
		os.Exit(1)
	}
	var b supportBundle
	if err := json.Unmarshal(pt, &b); err != nil {
		fmt.Fprintln(os.Stderr, "malformed bundle")
		os.Exit(1)
	}
	// The expiry the member sealed INSIDE the bundle is the one that counts —
	// nothing the server (or we) do to the row can extend it.
	if b.Exp <= now() {
		fmt.Fprintf(os.Stderr, "this grant expired %s — ask the member to share again\n",
			time.UnixMilli(b.Exp).Format("2006-01-02 15:04"))
		os.Exit(1)
	}
	fmt.Printf("── %s · conversation %d · shared by %s <%s> · grant expires %s ──\n\n",
		b.Team, b.ConversationID, b.SharedBy.Name, b.SharedBy.Email,
		time.UnixMilli(b.Exp).Format("2006-01-02 15:04"))
	if b.Note != "" {
		fmt.Printf("member's note: %s\n\n", b.Note)
	}
	fmt.Printf("Subject: %s\n\n", b.Subject)
	for _, m := range b.Messages {
		dir := "→ them"
		if m.Inbound {
			dir = "← them"
		}
		body := m.Text
		if body == "" { // flatten HTML for the terminal, untruncated
			body = strings.TrimSpace(reSpace.ReplaceAllString(reTags.ReplaceAllString(m.HTML, " "), " "))
		}
		fmt.Printf("[%s] %s (%s)\n%s\n\n", time.UnixMilli(m.At).Format("Jan 2 15:04"), m.Who, dir, body)
	}
	fmt.Printf("(%s — internal notes and drafts are never included in a grant)\n",
		countLabelGo(len(b.Messages), "message"))
}

func countLabelGo(n int, singular string) string {
	if n == 1 {
		return fmt.Sprintf("%d %s", n, singular)
	}
	return fmt.Sprintf("%d %ss", n, singular)
}
