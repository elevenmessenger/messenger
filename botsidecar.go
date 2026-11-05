package main

import "strings"

// carlosSidecarConfig is what a bot running as a CARLOS sidecar works out
// for itself (#340 replaced by the separate-app shape): one `eleven-bots`
// app hosts a bot sidecar per space, and every sidecar of that app reads
// the same config bundle — the one bundle no chat server ever reads, so the
// ANTHROPIC_API_KEY and the invites live there. What differs per space is
// derived from the sidecar's own name, which is the space's first label:
//
//	CARLOS_SIDECAR_HOST = <label>.<app>.<sqid>.sidecar.internal
//	base     https://<label>.<LCHAT_SPACE_DOMAIN>
//	sessions /data/<CARLOS_SIDECAR_HOST>.db#Claude / #Eleven — the worker's
//	         own database, the one file the platform replicates and restores
//	         wherever the worker wakes (internal/client/sessiondb.go)
//	invites  LCHAT_INVITE_<LABEL> / LCHAT_ELEVEN_INVITE_<LABEL>, LABEL upper-
//	         cased with '-' → '_' (one-time; ignored once a session exists)
//
// Explicit LCHAT_BASE / LCHAT_*_SESSION / LCHAT_*_INVITE still win, so a
// hand-run bot and our router boxes' lchat-bot@ units are unchanged. ok is
// false when the process isn't a CARLOS sidecar or LCHAT_SPACE_DOMAIN is
// unset — the caller then falls back to the plain env contract.
type carlosSidecarConfig struct {
	base                     string
	claudeSession, elevenSes string
	claudeInvite, elevenInv  string
}

func carlosSidecarDefaults(getenv func(string) string) (carlosSidecarConfig, bool) {
	host := strings.TrimSpace(getenv("CARLOS_SIDECAR_HOST"))
	domain := strings.Trim(strings.TrimSpace(getenv("LCHAT_SPACE_DOMAIN")), ".")
	if host == "" || domain == "" || !strings.HasSuffix(host, ".sidecar.internal") {
		return carlosSidecarConfig{}, false
	}
	label, _, _ := strings.Cut(host, ".")
	if label == "" {
		return carlosSidecarConfig{}, false
	}
	dataDir := strings.TrimRight(getenv("LCHAT_SIDECAR_DATA_DIR"), "/")
	if dataDir == "" {
		dataDir = "/data"
	}
	db := dataDir + "/" + host + ".db"
	key := strings.ToUpper(strings.ReplaceAll(label, "-", "_"))
	return carlosSidecarConfig{
		base:          "https://" + label + "." + domain,
		claudeSession: db + "#Claude",
		elevenSes:     db + "#Eleven",
		claudeInvite:  getenv("LCHAT_INVITE_" + key),
		elevenInv:     getenv("LCHAT_ELEVEN_INVITE_" + key),
	}, true
}
