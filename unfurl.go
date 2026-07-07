package main

import (
	"errors"
	"fmt"
	"html"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// Link (OpenGraph) previews. The server fetches a posted URL only long enough to
// extract its title/description/image, then caches the result. This is the one
// place the server sees plaintext URLs (message text stays encrypted); it can be
// disabled later if that trade-off stops being acceptable.

const (
	previewFreshTTL = 7 * 24 * 60 * 60 // serve-stale-after, then refresh in the background
	previewFailTTL  = 60 * 60          // retry failed/blank lookups sooner
	previewMaxBytes = 512 * 1024       // only read the start of the page
	previewTimeout  = 6 * time.Second
)

// LinkPreview is the cached unfurl result (also the JSON shape sent to clients).
type LinkPreview struct {
	URL         string `json:"url"`
	Title       string `json:"title"`
	Description string `json:"description"`
	Image       string `json:"image"`
	OK          bool   `json:"ok"`
	FetchedAt   int64  `json:"-"`
}

// allowPrivatePreviewHosts is flipped on only in tests (so an httptest server on
// loopback can be fetched); in production the SSRF guard always applies.
var allowPrivatePreviewHosts = false

// isPublicIP rejects loopback/private/link-local/CGNAT/unspecified addresses so a
// posted URL can't make the server probe its own network (SSRF).
func isPublicIP(ip net.IP) bool {
	if ip == nil {
		return false
	}
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() || ip.IsMulticast() || ip.IsUnspecified() {
		return false
	}
	// 100.64.0.0/10 (CGNAT) — not covered by IsPrivate.
	if v4 := ip.To4(); v4 != nil && v4[0] == 100 && v4[1] >= 64 && v4[1] <= 127 {
		return false
	}
	return true
}

// guardDialControl blocks any connection whose *resolved* IP is not public, so a
// server-side fetch can't be pointed at the server's own network (SSRF). Shared
// by the unfurl fetcher and the Web Push sender — both dial attacker-influenced
// hosts. Checking at dial time (not on the pre-resolution hostname) also defeats
// DNS rebinding: every connection and redirect hop is re-validated. Honors
// allowPrivatePreviewHosts so tests can reach a loopback httptest server.
func guardDialControl(network, address string, _ syscall.RawConn) error {
	if allowPrivatePreviewHosts {
		return nil
	}
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	if !isPublicIP(net.ParseIP(host)) {
		return fmt.Errorf("blocked non-public address %s", address)
	}
	return nil
}

// ogClient fetches preview pages. Its dialer checks the *resolved* IP of every
// connection, which also defeats DNS-rebinding (each hop is re-validated).
var ogClient = &http.Client{
	Timeout: previewTimeout,
	Transport: &http.Transport{
		DialContext: (&net.Dialer{
			Timeout: previewTimeout,
			Control: guardDialControl,
		}).DialContext,
		TLSHandshakeTimeout:   previewTimeout,
		ResponseHeaderTimeout: previewTimeout,
		DisableKeepAlives:     true,
	},
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 {
			return errors.New("too many redirects")
		}
		if req.URL.Scheme != "http" && req.URL.Scheme != "https" {
			return errors.New("non-http redirect")
		}
		return nil
	},
}

// fetchOG downloads a URL and parses its OpenGraph/HTML metadata.
func fetchOG(rawURL string) (LinkPreview, error) {
	pv := LinkPreview{URL: rawURL}
	req, err := http.NewRequest("GET", rawURL, nil)
	if err != nil {
		return pv, err
	}
	req.Header.Set("User-Agent", "lchat-linkpreview/1.0 (+https://elevenmessenger.com)")
	req.Header.Set("Accept", "text/html,application/xhtml+xml")

	resp, err := ogClient.Do(req)
	if err != nil {
		return pv, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return pv, fmt.Errorf("status %d", resp.StatusCode)
	}
	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	if !strings.Contains(ct, "text/html") && !strings.Contains(ct, "xhtml") {
		return pv, errors.New("not html")
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, previewMaxBytes))
	if err != nil {
		return pv, err
	}
	return parseOG(string(body), rawURL), nil
}

var (
	metaTagRe = regexp.MustCompile(`(?is)<meta\b[^>]*>`)
	titleRe   = regexp.MustCompile(`(?is)<title[^>]*>(.*?)</title>`)
	attrRe    = regexp.MustCompile(`(?is)([a-z][a-z0-9:_-]*)\s*=\s*("([^"]*)"|'([^']*)'|([^\s"'>]+))`)
	tagRe     = regexp.MustCompile(`(?is)<[^>]+>`)
)

func tagAttrs(tag string) map[string]string {
	out := map[string]string{}
	for _, m := range attrRe.FindAllStringSubmatch(tag, -1) {
		val := m[3]
		if val == "" && m[4] != "" {
			val = m[4]
		}
		if val == "" && m[5] != "" {
			val = m[5]
		}
		out[strings.ToLower(m[1])] = html.UnescapeString(val)
	}
	return out
}

// parseOG extracts a preview from page HTML. og:* wins, then twitter:*, then the
// <title>/<meta description> fallbacks. A relative og:image is resolved absolute.
func parseOG(body, pageURL string) LinkPreview {
	pv := LinkPreview{URL: pageURL}
	for _, tag := range metaTagRe.FindAllString(body, -1) {
		a := tagAttrs(tag)
		key := a["property"]
		if key == "" {
			key = a["name"]
		}
		content := a["content"]
		if content == "" {
			continue
		}
		switch strings.ToLower(key) {
		case "og:title", "twitter:title":
			if pv.Title == "" {
				pv.Title = content
			}
		case "og:description", "twitter:description", "description":
			if pv.Description == "" {
				pv.Description = content
			}
		case "og:image", "og:image:url", "og:image:secure_url", "twitter:image", "twitter:image:src":
			if pv.Image == "" {
				pv.Image = content
			}
		}
	}
	if pv.Title == "" {
		if m := titleRe.FindStringSubmatch(body); m != nil {
			pv.Title = strings.TrimSpace(html.UnescapeString(tagRe.ReplaceAllString(m[1], "")))
		}
	}
	if pv.Image != "" {
		pv.Image = resolveImageURL(pageURL, pv.Image)
	}
	pv.Title = truncate(strings.TrimSpace(pv.Title), 300)
	pv.Description = truncate(strings.TrimSpace(pv.Description), 500)
	pv.OK = pv.Title != "" || pv.Image != ""
	return pv
}

// resolveImageURL makes an og:image absolute and keeps only http(s) results.
func resolveImageURL(pageURL, img string) string {
	base, err := url.Parse(pageURL)
	if err != nil {
		return ""
	}
	ref, err := url.Parse(strings.TrimSpace(img))
	if err != nil {
		return ""
	}
	abs := base.ResolveReference(ref)
	if abs.Scheme != "http" && abs.Scheme != "https" {
		return ""
	}
	return abs.String()
}

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return strings.TrimSpace(string(r[:n])) + "…"
}
