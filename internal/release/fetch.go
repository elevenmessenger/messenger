package release

import (
	"fmt"
	"io"
	"log"
	"net/http"
	"time"
)

// FetchFrom downloads and signature-verifies the channel feed
// from one URL.
func FetchFrom(url string) (*Manifest, error) {
	pub, err := PubKey()
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 2 * time.Minute}
	resp, err := client.Get(url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("fetch manifest: %s", resp.Status)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	return Verify(pub, raw)
}

// Fetch reads the channel feed, falling back to the S3 mirror
// (LCHAT_RELEASE_MIRROR_URL) when the primary fetch fails — or when it
// verifies but is STALE: GitHub's CDN has served a pre-publish manifest for
// minutes after a clobber, which errors nowhere. Stale here means a
// generated_at strictly older than lastAccepted, the newest feed the caller
// ever accepted (a box's anti-replay stamp); a feed equal to it is
// indistinguishable from "no new release", so it never consults the mirror —
// the hourly pass stays a single request in the steady state. Signature
// verification is identical on both paths (the mirror adds availability,
// never trust), and every fallback logs loudly. The instance-side
// availability checker keeps no stamp (zero lastAccepted), so only outright
// primary failure falls back.
func Fetch(url string, lastAccepted time.Time) (*Manifest, error) {
	m, err := FetchFrom(url)
	base := MirrorURL
	if base == "" {
		return m, err
	}
	stale := err == nil && m.GeneratedAt.Before(lastAccepted)
	if err == nil && !stale {
		return m, nil
	}
	murl := MirrorManifestURL(base)
	mm, merr := FetchFrom(murl)
	switch {
	case err != nil && merr != nil:
		log.Printf("update: primary feed failed (%v); mirror %s failed too (%v)", err, murl, merr)
		return nil, err
	case err != nil:
		log.Printf("update: primary feed failed (%v) — using mirror %s (signature verified)", err, murl)
		return mm, nil
	case merr != nil:
		log.Printf("update: primary feed is stale (generated_at %s < last accepted %s) and mirror %s failed (%v) — keeping the primary result",
			m.GeneratedAt.Format(time.RFC3339), lastAccepted.Format(time.RFC3339), murl, merr)
		return m, nil
	case mm.GeneratedAt.After(m.GeneratedAt):
		log.Printf("update: primary feed is stale (generated_at %s < last accepted %s) — using fresher mirror %s (generated_at %s)",
			m.GeneratedAt.Format(time.RFC3339), lastAccepted.Format(time.RFC3339), murl, mm.GeneratedAt.Format(time.RFC3339))
		return mm, nil
	}
	// The mirror is no fresher: the stale primary stands, and updatePass's
	// replay check refuses it — the mirror never masks a replayed feed.
	return m, nil
}
