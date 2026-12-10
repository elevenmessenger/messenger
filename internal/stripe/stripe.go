// Package stripe holds what the cloud's billing and the instance's in-space
// payments share about Stripe, so the two can't drift: webhook signature
// checks (and, for tests, signed headers) and the single-charge ceiling.
package stripe

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// SignatureTolerance bounds how stale a webhook's signed timestamp may be —
// Stripe's own recommended replay window.
const SignatureTolerance = 5 * time.Minute

// MaxChargeMinor is Stripe's 8-digit cap on a single payment, in minor units.
const MaxChargeMinor = 99_999_999

// VerifySignature checks a Stripe-Signature header against the raw
// payload: HMAC-SHA256(secret, "<t>.<payload>") must match one of the v1
// signatures, and t must be within the replay tolerance of now. Pure (now is a
// parameter) so tests can pin time.
func VerifySignature(payload []byte, header, secret string, now time.Time) bool {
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
	if d := now.Sub(time.Unix(t, 0)); d > SignatureTolerance || d < -SignatureTolerance {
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

// SignatureHeader builds a valid Stripe-Signature header for payload at time now —
// what Stripe sends, so tests can deliver webhooks without Stripe.
func SignatureHeader(payload []byte, secret string, now time.Time) string {
	ts := fmt.Sprintf("%d", now.Unix())
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts + "."))
	mac.Write(payload)
	return "t=" + ts + ",v1=" + hex.EncodeToString(mac.Sum(nil))
}
