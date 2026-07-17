package main

// 🤖 `jelly demo` — ingests one of Jelly's db/demo-data/*.json fixtures so the
// two implementations can be compared side by side. Incoming demo mail flows
// through the REAL inbound pipeline (threading via In-Reply-To chaining,
// contact creation, the rules engine) exactly as Jelly's setup-demo.rb routes
// its fixtures through ActionMailbox. Dates are shifted so the newest event
// lands yesterday, preserving each event's day offset and time of day.
//
// The demo command mints the team keypair itself — the one bootstrap path
// where key material exists server-side, held in memory for the run and
// emitted only as the #fragment of the printed sign-in links (the production
// path is browser-side generation via /setup).

import (
	"encoding/json"
	"flag"
	"fmt"
	"hash/fnv"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

type demoFile struct {
	Name             string `json:"name"`
	AccountAddresses []struct {
		Name         string `json:"name"`
		EmailAddress string `json:"email_address"`
	} `json:"account_addresses"`
	TeamMembers []struct {
		Name       string `json:"name"`
		Email      string `json:"email"`
		Signature  string `json:"signature"`
		AvatarPath string `json:"avatar_path"` // local portrait file (Rails-root-relative)
		AvatarSet  string `json:"avatar_set"`  // "m"/"f" → a mockmind portrait
	} `json:"team_members"`
	Labels map[string]struct {
		Color string `json:"color"`
		Rule  string `json:"rule"`
	} `json:"labels"`
	Contacts map[string]struct {
		Name string `json:"name"`
	} `json:"contacts"`
	Conversations []demoConversation `json:"conversations"`

	fixtureDir string // directory of the JSON file, for resolving avatar_path
}

// ---- demo avatars ------------------------------------------------------------
// setup-demo.rb gives every demo member a face: an avatar_path fixture file,
// or a mockmind-api.uifaces.co portrait picked from its m/f id sets (random
// fallback otherwise). Same sources here, picked deterministically per member
// so a rebuilt team keeps its faces. Everything is best-effort — a missing
// file or dead network just leaves that member on gravatar/initials.

var demoAvatarSets = map[string][]int{
	"m": {75, 80, 85, 90, 92, 99, 100, 104, 112, 122},
	"f": {82, 84, 93, 95, 97, 114, 116, 124, 125, 129},
}

// Nil outside `jelly demo` (runDemo sets it), so tests that call buildDemo
// directly never touch the network.
var demoAvatarClient *http.Client

func demoAvatarBytes(fixtureDir, avatarPath, avatarSet, email string) []byte {
	if avatarPath != "" {
		// Rails resolves avatar_path against Rails.root; try the likely roots
		// for both invocation styles (their repo's JSON, our mirrored one).
		for _, p := range []string{
			avatarPath,
			filepath.Join(fixtureDir, "..", "..", avatarPath),
			filepath.Join(fixtureDir, "files", filepath.Base(avatarPath)),
		} {
			if b, err := os.ReadFile(p); err == nil {
				return b
			}
		}
		return nil
	}
	if demoAvatarClient == nil {
		return nil
	}
	h := fnv.New32a()
	h.Write([]byte(strings.ToLower(email)))
	id := 1 + int(h.Sum32())%129
	if ids := demoAvatarSets[avatarSet]; len(ids) > 0 {
		id = ids[int(h.Sum32())%len(ids)]
	}
	resp, err := demoAvatarClient.Get(fmt.Sprintf("https://mockmind-api.uifaces.co/content/human/%d.jpg", id))
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 512<<10))
	if err != nil || len(b) == 0 {
		return nil
	}
	return b
}

type demoConversation struct {
	AccountAddress string      `json:"account_address"`
	Subject        string      `json:"subject"`
	Events         []demoEvent `json:"events"`
}

type demoEvent struct {
	Type          string   `json:"type"`
	Direction     string   `json:"direction"`
	From          string   `json:"from"`
	To            []string `json:"to"`
	Cc            []string `json:"cc"`
	SentBy        string   `json:"sent_by"`
	Body          string   `json:"body"`
	By            string   `json:"by"`
	AssignedTo    string   `json:"assigned_to"`
	AssignedBy    string   `json:"assigned_by"`
	Label         string   `json:"label"`
	SkipSignature bool     `json:"skip_signature"`
	Date          string   `json:"date"`
}

const demoDateLayout = "2006-01-02 15:04:05"

// demoLabelColor picks a colour from Jelly's palette for fixture labels that
// don't name one — deterministic per team+label (Rails seeds rand with the
// team slug for the same reason: stable across rebuilds).
var demoPalette = []string{
	"cherry", "apricot", "pineapple", "gooseberry", "mint", "juniper",
	"blueberry", "huckleberry", "grape", "plum", "rhubarb", "strawberry",
	"cherry-dark", "apricot-dark", "pineapple-dark", "gooseberry-dark",
	"mint-dark", "juniper-dark", "blueberry-dark", "huckleberry-dark",
	"grape-dark", "plum-dark", "rhubarb-dark", "strawberry-dark",
}

func demoLabelColor(team, name string) string {
	h := 0
	for _, r := range team + "/" + name {
		h = h*31 + int(r)
	}
	if h < 0 {
		h = -h
	}
	return demoPalette[h%len(demoPalette)]
}

func (e *demoEvent) time() time.Time {
	t, err := time.ParseInLocation(demoDateLayout, e.Date, time.Local)
	if err != nil {
		return time.Time{}
	}
	return t
}

// shiftDate maps fixture dates onto the present: the latest event lands
// yesterday, everything else keeps its day offset and time of day (Jelly's
// shift_date).
func shiftDate(orig, latest time.Time) time.Time {
	dayDiff := orig.Truncate(24*time.Hour).Sub(latest.Truncate(24*time.Hour)) / (24 * time.Hour)
	base := time.Now().Truncate(24*time.Hour).AddDate(0, 0, -1).AddDate(0, 0, int(dayDiff))
	sinceMidnight := orig.Sub(orig.Truncate(24 * time.Hour))
	return base.Add(sinceMidnight)
}

func runDemo(args []string) {
	fset := flag.NewFlagSet("demo", flag.ExitOnError)
	file := fset.String("file", "", "path to a Jelly demo-data JSON (e.g. testdata/demo/demo-team-sample.json)")
	dbPath := fset.String("db", "", "sqlite database to (re)create; default demo-<team>.db")
	baseURL := fset.String("base-url", "http://localhost:2318", "URL the sign-in links point at")
	fset.Parse(args)
	if *file == "" {
		log.Fatal("jelly demo --file <demo-data.json> [--db path] [--base-url url]")
	}
	raw, err := os.ReadFile(*file)
	if err != nil {
		log.Fatalf("read demo file: %v", err)
	}
	var d demoFile
	if err := json.Unmarshal(raw, &d); err != nil {
		log.Fatalf("parse demo file: %v", err)
	}
	d.fixtureDir = filepath.Dir(*file)
	demoAvatarClient = &http.Client{Timeout: 15 * time.Second}
	if *dbPath == "" {
		*dbPath = "demo-" + slugify(d.Name) + ".db"
	}
	// A demo build is a reset, like Jelly's destroy_all: the file goes away.
	os.Remove(*dbPath)
	os.Remove(*dbPath + "-wal")
	os.Remove(*dbPath + "-shm")

	db, err := openDB(*dbPath)
	if err != nil {
		log.Fatalf("open db: %v", err)
	}
	s := &Server{db: db, baseHost: slugify(d.Name) + ".letsjelly.test"}

	priv, links, err := s.buildDemo(&d)
	if err != nil {
		log.Fatalf("build demo: %v", err)
	}
	inboundTok := randomToken()
	s.setConfig("inbound_token_hash", hashToken(inboundTok))

	// A vendor support keypair for exercising the share-with-support flow
	// end-to-end against the demo (production mints ONE of these fleet-wide
	// with `jelly support keygen`; the demo gets its own throwaway).
	supportKeyPath := strings.TrimSuffix(*dbPath, ".db") + "-support.key"
	if supportPub, supportPriv, err := newTeamKeypair(); err == nil {
		s.setConfig("support_pub", supportPub)
		os.WriteFile(supportKeyPath, supportPriv, 0o600)
	}

	// The Rails app's sessions/_dev_logins affordance: one-click sign-in on
	// /signin, for demo teams only. The fragments (member token + team key)
	// land in a 0600 file next to the DB — the one deliberate dev-only breach
	// of "secrets never touch server-readable storage" — and the server only
	// serves it when started with JELLY_DEV_LOGINS=1.
	devLogins := devLoginsFile{Team: d.Name}
	for _, l := range links {
		devLogins.Logins = append(devLogins.Logins, devLogin{
			Name: l.name, Email: l.email, Role: l.role,
			Fragment: l.token + "." + b64url(priv),
		})
	}
	if blob, err := json.MarshalIndent(devLogins, "", "  "); err == nil {
		os.WriteFile(*dbPath+".devlogins.json", blob, 0o600)
	}

	fmt.Printf("\nDemo team %q built into %s\n\n", d.Name, *dbPath)
	fmt.Printf("Serve it:   JELLY_DEV_LOGINS=1 JELLY_DB=%s ./jelly\n", *dbPath)
	fmt.Printf("            then open %s/signin — one-click dev logins, like the Rails\n", *baseURL)
	fmt.Printf("            sign-in page (drop JELLY_DEV_LOGINS to turn the picker off)\n\n")
	fmt.Println("Sign-in links (the #fragment carries the member token + team private key —")
	fmt.Println("it never reaches the server; each browser keeps it in localStorage):")
	for _, l := range links {
		fmt.Printf("  %-22s %s/signin#%s.%s\n", l.name+":", *baseURL, l.token, b64url(priv))
	}
	fmt.Printf("\nServer-key mode (encrypted at rest, server can read, server-side search):\n")
	fmt.Printf("  JELLY_TEAM_KEY=%s JELLY_DB=%s ./jelly\n", b64url(priv), *dbPath)
	fmt.Printf("  then sign-in links need only the token before the dot.\n")
	fmt.Printf("\nPostmark inbound webhook: %s/api/inbound/postmark?token=%s\n", *baseURL, inboundTok)
	fmt.Printf("\nVendor support key (for the share-with-support flow): %s\n", supportKeyPath)
	fmt.Printf("  read a grant:  ./jelly support shares --db %s\n", *dbPath)
	fmt.Printf("                 ./jelly support open --db %s --share <id> --key %s\n", *dbPath, supportKeyPath)
}

type demoLink struct {
	name  string
	email string
	role  string
	token string
}

// buildDemo does all the work; split from runDemo so tests can drive it
// against an in-memory Server and get the private key back.
func (s *Server) buildDemo(d *demoFile) (privPKCS8 []byte, links []demoLink, err error) {
	pub, priv, err := newTeamKeypair()
	if err != nil {
		return nil, nil, err
	}
	s.setConfig("team_pub", pub)
	s.setConfig("team_name", d.Name)
	s.setConfig("host", s.baseHost)
	s.setConfig("setup_complete", "1")

	if _, err := s.db.Exec(`INSERT INTO mailboxes(name,slug,is_default) VALUES('Inbox','inbox',1)`); err != nil {
		return nil, nil, err
	}
	for _, a := range d.AccountAddresses {
		s.db.Exec(`INSERT INTO account_addresses(email,name) VALUES(?,?)`, strings.ToLower(a.EmailAddress), a.Name)
	}

	memberByEmail := map[string]int64{}
	for i, tm := range d.TeamMembers {
		role := "member"
		if i == 0 {
			role = "owner" // fixture order matters: first member owns the team
		}
		tok := randomToken()
		id, err := s.createMember(tm.Name, strings.ToLower(tm.Email), role, tok, now())
		if err != nil {
			return nil, nil, fmt.Errorf("member %s: %w", tm.Email, err)
		}
		if tm.Signature != "" {
			if sealed, err := sealJSON(pub, map[string]string{"html": tm.Signature}); err == nil {
				s.db.Exec(`UPDATE members SET signature_sealed=? WHERE id=?`, sealed, id)
			}
		}
		if img := demoAvatarBytes(d.fixtureDir, tm.AvatarPath, tm.AvatarSet, tm.Email); img != nil {
			// Stored exactly as a browser upload would be: sealed to the team
			// public key, raw bytes in the avatars table.
			if sealed, err := sealBytes(pub, img); err == nil {
				if blob, err := b64urlDecode(sealed); err == nil {
					s.db.Exec(`INSERT INTO avatars(member_id,sealed_bytes,updated_at) VALUES(?,?,?)`, id, blob, now())
				}
			}
		}
		memberByEmail[strings.ToLower(tm.Email)] = id
		s.addMemberToDefaultMailbox(id)
		links = append(links, demoLink{name: tm.Name, email: strings.ToLower(tm.Email), role: role, token: tok})
	}

	labelByName := map[string]int64{}
	labelNames := make([]string, 0, len(d.Labels))
	for name := range d.Labels {
		labelNames = append(labelNames, name)
	}
	sort.Strings(labelNames) // deterministic ids across runs
	for _, name := range labelNames {
		spec := d.Labels[name]
		color := spec.Color
		if !labelColors[color] {
			color = demoLabelColor(d.Name, name)
		}
		res, err := s.db.Exec(`INSERT INTO labels(name,color) VALUES(?,?)`, name, color)
		if err != nil {
			return nil, nil, err
		}
		id, _ := res.LastInsertId()
		labelByName[name] = id
		if spec.Rule != "" {
			// A label "rule" in the fixture = Jelly's any_address-contains
			// MailRule that applies the label.
			rres, _ := s.db.Exec(`INSERT INTO rules(description,condition_operator,active,action_add_label_id,created_at)
				VALUES(?,?,1,?,?)`, "Label "+name, "all_conditions", id, now())
			rid, _ := rres.LastInsertId()
			s.db.Exec(`INSERT INTO rule_conditions(rule_id,criteria_type,criteria_value,match_mode)
				VALUES(?,?,?,?)`, rid, "any_address", spec.Rule, "contains")
		}
	}

	// Latest event across the whole fixture anchors the date shift.
	var latest time.Time
	for _, c := range d.Conversations {
		for _, e := range c.Events {
			if t := e.time(); t.After(latest) {
				latest = t
			}
		}
	}

	for ci := range d.Conversations {
		if err := s.buildDemoConversation(&d.Conversations[ci], d, memberByEmail, labelByName, latest); err != nil {
			return nil, nil, fmt.Errorf("conversation %q: %w", d.Conversations[ci].Subject, err)
		}
	}
	s.bump()
	return priv, links, nil
}

func (s *Server) buildDemoConversation(c *demoConversation, d *demoFile, memberByEmail map[string]int64, labelByName map[string]int64, latest time.Time) error {
	events := make([]demoEvent, len(c.Events))
	copy(events, c.Events)
	sort.SliceStable(events, func(i, j int) bool { return events[i].time().Before(events[j].time()) })

	var convID int64
	var lastMessageID string // RFC id of the previous mail, for In-Reply-To chaining
	member := func(email string) int64 { return memberByEmail[strings.ToLower(email)] }

	for _, ev := range events {
		at := shiftDate(ev.time(), latest)
		atMs := at.UnixMilli()
		switch ev.Type {
		case "message":
			if ev.Direction == "incoming" {
				fromName := ""
				if ct, ok := d.Contacts[ev.From]; ok {
					fromName = ct.Name
				}
				to := []emailAddr{}
				for _, t := range ev.To {
					to = append(to, emailAddr{Email: t})
				}
				if len(to) == 0 {
					to = []emailAddr{{Email: c.AccountAddress}}
				}
				cc := []emailAddr{}
				for _, t := range ev.Cc {
					cc = append(cc, emailAddr{Email: t})
				}
				subject := c.Subject
				if lastMessageID != "" {
					subject = "Re: " + subject
				}
				e := &inboundEmail{
					MessageID: randomToken() + "@demo",
					InReplyTo: lastMessageID,
					From:      emailAddr{Email: ev.From, Name: fromName},
					To:        to, Cc: cc,
					Subject: subject,
					HTML:    ev.Body,
					Date:    at,
				}
				cid, _, _, err := s.ingestInbound(e)
				if err != nil {
					return err
				}
				convID = cid
				lastMessageID = e.MessageID
			} else { // outgoing
				mid := member(ev.SentBy)
				body := ev.Body
				if !ev.SkipSignature && mid != 0 {
					// (Jelly's importer checks a misspelled key and appends
					// the signature unconditionally; we honour the flag.)
					for _, tm := range d.TeamMembers {
						if strings.EqualFold(tm.Email, ev.SentBy) && tm.Signature != "" {
							body += "<br><br>" + tm.Signature
						}
					}
				}
				if convID == 0 {
					subjectSealed, err := sealJSON(s.teamPub(), map[string]string{"subject": cleanSubject(c.Subject)})
					if err != nil {
						return err
					}
					res, err := s.db.Exec(`INSERT INTO conversations(subject_sealed,status,created_at) VALUES(?, 'open', ?)`,
						subjectSealed, atMs)
					if err != nil {
						return err
					}
					convID, _ = res.LastInsertId()
					if mb := s.defaultMailboxID(); mb != 0 {
						s.db.Exec(`INSERT OR IGNORE INTO conversation_mailboxes(conversation_id,mailbox_id) VALUES(?,?)`, convID, mb)
					}
				}
				to := []emailAddr{}
				for _, t := range ev.To {
					to = append(to, emailAddr{Email: t})
				}
				cc := []emailAddr{}
				for _, t := range ev.Cc {
					cc = append(cc, emailAddr{Email: t})
				}
				var senderName string
				var fromAddrName string
				s.db.QueryRow(`SELECT name FROM members WHERE id=?`, mid).Scan(&senderName)
				s.db.QueryRow(`SELECT name FROM account_addresses WHERE email=?`, strings.ToLower(ev.From)).Scan(&fromAddrName)
				subject := c.Subject
				if lastMessageID != "" {
					subject = "Re: " + subject
				}
				messageID := randomToken() + "@" + s.baseHost
				var prevRowID int64
				s.db.QueryRow(`SELECT id FROM messages WHERE conversation_id=? ORDER BY sent_at DESC, id DESC LIMIT 1`, convID).Scan(&prevRowID)
				sealed, err := sealJSON(s.teamPub(), sealedMessage{
					Subject: subject,
					From:    emailAddr{Email: strings.ToLower(ev.From), Name: strings.TrimSpace(senderName + " (" + firstNonEmpty(fromAddrName, d.Name) + ")")},
					To:      to, Cc: cc,
					HTML: body,
				})
				if err != nil {
					return err
				}
				if _, err := s.storeOutbound(convID, mid, messageID, prevRowID, sealed, textPreview("", body), atMs); err != nil {
					return err
				}
				kind := "reply_sent"
				if prevRowID == 0 {
					kind = "message_sent"
				}
				s.logActivity(convID, kind, mid, 0, "", atMs)
				lastMessageID = messageID
				// Outbound recipients become contacts, as on the live path.
				for _, a := range append(to, cc...) {
					if a.Email != "" && !s.isTeamAddress(a.Email) {
						name := ""
						if ct, ok := d.Contacts[a.Email]; ok {
							name = ct.Name
						}
						s.findOrCreateContact(a.Email, name)
					}
				}
			}
		case "comment":
			if convID == 0 {
				continue
			}
			sealed, err := sealJSON(s.teamPub(), map[string]string{"text": ev.Body})
			if err != nil {
				return err
			}
			s.db.Exec(`INSERT INTO comments(conversation_id,member_id,sealed,created_at) VALUES(?,?,?,?)`,
				convID, member(ev.By), sealed, atMs)
			s.logActivity(convID, "comment_added", member(ev.By), 0, "", atMs)
		case "assignment":
			if convID == 0 {
				continue
			}
			to := member(ev.AssignedTo)
			by := member(ev.AssignedBy)
			if by == 0 {
				by = to // no assigner in the fixture = claimed it themselves
			}
			s.db.Exec(`INSERT OR IGNORE INTO assignments(conversation_id,member_id,created_at) VALUES(?,?,?)`, convID, to, atMs)
			kind := "assigned"
			if by == to {
				kind = "claimed"
			}
			s.logActivity(convID, kind, by, to, "", atMs)
		case "archive":
			if convID == 0 {
				continue
			}
			s.db.Exec(`UPDATE conversations SET status='archived', status_changed_at=? WHERE id=?`, atMs, convID)
			s.logActivity(convID, "archived", member(ev.By), 0, "", atMs)
		case "unarchive":
			if convID == 0 {
				continue
			}
			s.db.Exec(`UPDATE conversations SET status='open', status_changed_at=? WHERE id=?`, atMs, convID)
			s.logActivity(convID, "reopened", member(ev.By), 0, "", atMs)
		case "ignore":
			if convID == 0 {
				continue
			}
			mid := member(ev.By)
			s.db.Exec(`INSERT OR IGNORE INTO ignores(conversation_id,member_id,created_at) VALUES(?,?,?)`, convID, mid, atMs)
			s.db.Exec(`INSERT INTO reads(conversation_id,member_id,last_seen_at) VALUES(?,?,?)
				ON CONFLICT(conversation_id,member_id) DO UPDATE SET last_seen_at=excluded.last_seen_at`, convID, mid, atMs)
			s.logActivity(convID, "ignored", mid, 0, "", atMs)
		case "label":
			if convID == 0 {
				continue
			}
			id, ok := labelByName[ev.Label]
			if !ok {
				res, err := s.db.Exec(`INSERT INTO labels(name,color) VALUES(?,?)`, ev.Label, demoLabelColor(d.Name, ev.Label))
				if err != nil {
					return err
				}
				id, _ = res.LastInsertId()
				labelByName[ev.Label] = id
			}
			s.db.Exec(`INSERT OR IGNORE INTO conversation_labels(conversation_id,label_id) VALUES(?,?)`, convID, id)
			s.logActivity(convID, "labeled", member(ev.By), id, "", atMs)
		}
	}
	return nil
}
