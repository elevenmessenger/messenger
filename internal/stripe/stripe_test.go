package stripe

import (
	"strings"
	"testing"
	"time"
)

func TestVerifySignature(t *testing.T) {
	payload := []byte(`{"hello":"world"}`)
	secret := "whsec_abc"
	now := time.Unix(1_900_000_000, 0)

	good := SignatureHeader(payload, secret, now)
	if !VerifySignature(payload, good, secret, now) {
		t.Error("valid signature rejected")
	}
	// Tolerance: inside ±5m passes, outside fails (either direction).
	if !VerifySignature(payload, good, secret, now.Add(4*time.Minute)) {
		t.Error("signature inside the window rejected")
	}
	if VerifySignature(payload, good, secret, now.Add(6*time.Minute)) {
		t.Error("stale signature accepted (replay window)")
	}
	if VerifySignature(payload, good, secret, now.Add(-6*time.Minute)) {
		t.Error("future-dated signature accepted")
	}
	// Tampered payload / wrong secret / v0-only fail.
	if VerifySignature([]byte(`{"hello":"tampered"}`), good, secret, now) {
		t.Error("tampered payload accepted")
	}
	if VerifySignature(payload, good, "whsec_other", now) {
		t.Error("wrong secret accepted")
	}
	v0 := strings.Replace(good, "v1=", "v0=", 1)
	if VerifySignature(payload, v0, secret, now) {
		t.Error("v0-only header accepted")
	}
	// An extra bogus v1 alongside the real one still passes (Stripe sends
	// multiples during secret rolls).
	multi := good + ",v1=" + strings.Repeat("00", 32)
	if !VerifySignature(payload, multi, secret, now) {
		t.Error("multiple v1 signatures: the valid one should win")
	}
}
