// Package stripesig checks (and, for tests, makes) Stripe webhook
// signatures. Shared by the cloud's billing webhook and the instance's
// in-space subscriptions webhook so the two can't drift.
package stripesig

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// Tolerance bounds how stale a webhook's signed timestamp may be — Stripe's
// own recommended replay window.
const Tolerance = 5 * time.Minute

// Verify checks a Stripe-Signature header against the raw
// payload: HMAC-SHA256(secret, "<t>.<payload>") must match one of the v1
// signatures, and t must be within the replay tolerance of now. Pure (now is a
// parameter) so tests can pin time.
func Verify(payload []byte, header, secret string, now time.Time) bool {
	var ts string
	var sigs [][]byte
	for _, part := range strings.Split(header, ",") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		switch k {
		case "t":
			ts = v
		case "v1":
			if sig, err := hex.DecodeString(v); err == nil {
				sigs = append(sigs, sig)
			}
		}
	}
	t, err := strconv.ParseInt(ts, 10, 64)
	if err != nil || len(sigs) == 0 {
		return false
	}
	if d := now.Sub(time.Unix(t, 0)); d > Tolerance || d < -Tolerance {
		return false
	}
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts))
	mac.Write([]byte("."))
	mac.Write(payload)
	want := mac.Sum(nil)
	for _, sig := range sigs {
		if hmac.Equal(sig, want) {
			return true
		}
	}
	return false
}

// Header builds a valid Stripe-Signature header for payload at time now —
// what Stripe sends, so tests can deliver webhooks without Stripe.
func Header(payload []byte, secret string, now time.Time) string {
	ts := fmt.Sprintf("%d", now.Unix())
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts + "."))
	mac.Write(payload)
	return "t=" + ts + ",v1=" + hex.EncodeToString(mac.Sum(nil))
}
