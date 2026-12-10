package client

import (
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strings"
)

// invitePrefix is the versioned fingerprint every minted link carries
// (web/static/invite.js buildInviteFragment). Older links are bare T.
const invitePrefix = "e1."

// 🤖 Short invite links (docs/short-links.md): https://<apex>/<label>#e1.<T>
// stands for https://<label>.<apex>/join/join#e1.<T>. The apex list and label
// shape are the same compiled constants as invite.js / internal/links/short.go /
// LChatCore InviteLink.swift, all pinned by test/invite-links.vectors.json —
// never configurable, so nothing can teach a client to send a secret
// somewhere else.
var (
	shortLinkApexes  = []string{"11ch.at", "dev.11ch.at"}
	shortLinkLabelRe = regexp.MustCompile(`^[0-9a-z]{3,32}$`)
	brandingKeyRe    = regexp.MustCompile(`^[a-z2-7]{8,32}$`)
)

// InviteLink is a parsed invite link: where to join, the secret T (never
// sent to the server), and the inviter's suggested pre-fill name (rides in the
// fragment for the same reason — the server must not see it).
type InviteLink struct {
	Base  string // scheme://host origin of the space (a short link's expanded origin)
	T     string // the invite secret (base64url)
	Name  string // suggested name ("" when the link carries none)
	Short bool   // the link was the short https://<apex>/<label> form
}

// ParseInviteLink parses a full invite link — https://host/join/<label>#<frag>,
// or the short https://11ch.at/<label>#e1.<frag> — mirroring
// web/static/invite.js parseInviteLink + parseInviteFragment: the fragment is
// "e1.<T>", "e1.<T>~<urlencoded name>" or "e1.<T>~<name>~<branding key>"
// (bare T on older links).
func ParseInviteLink(link string) (InviteLink, error) {
	bad := fmt.Errorf("client: that doesn't look like an invite link (expected https://…/join/…#… or https://11ch.at/…#…)")
	u, err := url.Parse(strings.TrimSpace(link))
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" || u.User != nil {
		return InviteLink{}, bad
	}
	// The ESCAPED fragment: u.Fragment is already percent-decoded, which would
	// turn a name's escaped "~" into a slot separator.
	frag := u.EscapedFragment()
	t, name := parseFragment(frag)
	if t == "" {
		return InviteLink{}, fmt.Errorf("client: the link is missing its #secret — copy the whole invite link")
	}
	base := u.Scheme + "://" + u.Host
	short := false
	if !strings.Contains(u.Path, "/join/") {
		label := strings.TrimPrefix(u.EscapedPath(), "/")
		apex := strings.ToLower(u.Hostname())
		if u.Scheme != "https" || u.Port() != "" || !slices.Contains(shortLinkApexes, apex) ||
			!shortLinkLabelRe.MatchString(label) || !strings.HasPrefix(frag, invitePrefix) {
			return InviteLink{}, bad
		}
		base, short = "https://"+label+"."+apex, true
	}
	return InviteLink{Base: base, T: t, Name: name, Short: short}, nil
}

// parseFragment splits "e1.<T>~<name>~<b>" into T and the decoded name (the
// branding key, a sealed space's third slot, is not part of the name).
func parseFragment(frag string) (t, name string) {
	parts := strings.Split(strings.TrimPrefix(frag, invitePrefix), "~")
	t = parts[0]
	rest := parts[1:]
	if len(parts) >= 3 && brandingKeyRe.MatchString(parts[len(parts)-1]) {
		rest = parts[1 : len(parts)-1]
	}
	if n, err := url.PathUnescape(strings.Join(rest, "~")); err == nil {
		name = n
	}
	return t, name
}
