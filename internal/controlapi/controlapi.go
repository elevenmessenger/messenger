// Package controlapi is the wire contract of the box's control daemon
// (controld): the request and stats shapes it speaks, and how a client on the
// same box finds its socket token and dials it. Shared by the daemon, the
// cloud provisioner that drives it, the router, and the instance's own stats
// report, so none of them can drift.
package controlapi

import (
	"bytes"
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// CreateRequest mirrors `lchat add-instance`'s options across the socket. AdminToken is the
// migration path (import an existing token) — unused by the cloud provisioner,
// kept so the control API can do everything the CLI can.
type CreateRequest struct {
	Host           string `json:"host"`
	AdminToken     string `json:"admin_token,omitempty"`
	AppStoreURL    string `json:"app_store_url,omitempty"`
	HomeOrigin     string `json:"home_origin,omitempty"`
	PushRelayURL   string `json:"push_relay_url,omitempty"`
	PushRelayToken string `json:"push_relay_token,omitempty"`
	Entitlement    string `json:"entitlement,omitempty"`
	// Name seeds the space's display name (→ LCHAT_GROUP_NAME; the create flow
	// asks for it up front). Sanitized + capped by addInstance; optional.
	Name string `json:"name,omitempty"`
	// Replication classes the space at birth (internal/registry's durability ladder)
	// so a free space never spends a single awake window on the streaming rung.
	Replication string `json:"replication,omitempty"`
	// HomeRegion is the space's placement region (multi-edge Phase 1,
	// docs/multi-edge.md): the mesh owns a space on a box whose LCHAT_MESH_REGION
	// matches its home_region (mesh.candidatesFor), so relocating a space is just
	// a home_region flip. The cloud provisioner stamps its own LCHAT_CLOUD_REGION
	// here at create; "" (the default) keeps the space region-agnostic — hashed
	// across the whole fleet exactly as before regions existed.
	HomeRegion string `json:"home_region,omitempty"`
}

// Stats is what the control daemon reports about one space: the reaper's
// guards plus the storage meter's byte count.
type Stats struct {
	Members int `json:"members"`
	// People is the non-agent member count — what per-seat billing charges
	// for (bots are free). Absent from pre-people controld responses, where
	// it decodes as 0; consumers fall back to Members.
	People        int   `json:"people"`
	SetupComplete bool  `json:"setup_complete"`
	HasContent    bool  `json:"has_content"`
	StorageBytes  int64 `json:"storage_bytes"`
	// Name is the space's name, sent only by the space itself and only while
	// it's public: a space whose admin sealed its name sends "" (the server
	// can't read it either). Shown to Eleven's operators.
	Name string `json:"name,omitempty"`
}

// ReadToken finds the control bearer token: systemd LoadCredential first
// (how the lchat-cloud unit receives it without the file being readable by the
// lchat user), then an explicit file path (dev).
func ReadToken() (string, error) {
	if dir := os.Getenv("CREDENTIALS_DIRECTORY"); dir != "" {
		if b, err := os.ReadFile(filepath.Join(dir, "control-token")); err == nil {
			return string(bytes.TrimRight(b, "\r\n")), nil
		}
	}
	if p := os.Getenv("LCHAT_CONTROL_TOKEN_FILE"); p != "" {
		b, err := os.ReadFile(p)
		if err != nil {
			return "", err
		}
		return string(bytes.TrimRight(b, "\r\n")), nil
	}
	return "", fmt.Errorf("no control token: need systemd LoadCredential=control-token:… or LCHAT_CONTROL_TOKEN_FILE")
}

// Client dials the control daemon's unix socket. Creation waits on a
// real instance start + health check, so the timeout is generous.
func Client(socket string) *http.Client {
	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			},
		},
	}
}
