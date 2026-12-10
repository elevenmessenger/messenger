package stripesig

import (
	"strings"
	"testing"
	"time"
)

func TestVerify(t *testing.T) {
	payload := []byte(`{"hello":"world"}`)
	secret := "whsec_abc"
	now := time.Unix(1_900_000_000, 0)

	good := Header(payload, secret, now)
	if !Verify(payload, good, secret, now) {
		t.Error("valid signature rejected")
	}
	// Tolerance: inside ±5m passes, outside fails (either direction).
	if !Verify(payload, good, secret, now.Add(4*time.Minute)) {
		t.Error("signature inside the window rejected")
	}
	if Verify(payload, good, secret, now.Add(6*time.Minute)) {
		t.Error("stale signature accepted (replay window)")
	}
	if Verify(payload, good, secret, now.Add(-6*time.Minute)) {
		t.Error("future-dated signature accepted")
	}
	// Tampered payload / wrong secret / v0-only fail.
	if Verify([]byte(`{"hello":"tampered"}`), good, secret, now) {
		t.Error("tampered payload accepted")
	}
	if Verify(payload, good, "whsec_other", now) {
		t.Error("wrong secret accepted")
	}
	v0 := strings.Replace(good, "v1=", "v0=", 1)
	if Verify(payload, v0, secret, now) {
		t.Error("v0-only header accepted")
	}
	// An extra bogus v1 alongside the real one still passes (Stripe sends
	// multiples during secret rolls).
	multi := good + ",v1=" + strings.Repeat("00", 32)
	if !Verify(payload, multi, secret, now) {
		t.Error("multiple v1 signatures: the valid one should win")
	}
}
