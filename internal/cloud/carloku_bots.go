package cloud

// 🤖 Bots on AI opt-in for spaces on Carloku (docs/cloud-on-carloku.md § AI
// opt-in). On the router box, cloud asked controld to stand a sidecar up
// (controlAttachBot → attachBot), and controld minted the bot's invite with
// the space's admin token. A space on Carloku has no controld, so:
//
//  1. The space mints its own Eleven invite (it owns its roster) and sends it
//     on the opt-in call it already makes (usage.go signalAIOptIn).
//  2. Cloud seals it into the bots app's default settings bundle as
//     LCHAT_ELEVEN_INVITE_<LABEL>, the name a bot sidecar reads for its own
//     space (internal/bot/sidecar_carlos.go). That bundle is read only by bot sidecars, and
//     holds the ANTHROPIC_API_KEY, which cloud never reads, writes or sees.
//  3. Cloud creates the space's sidecar on the bots app, named for the
//     space's label: the same record `carlos sidecars create` writes, and the
//     shape `ops carloku bots` gave the spaces moved by hand.
//
// The sidecar claims the invite on its first boot. Cloud unsets the invite a
// sweep later (sweepBotInvites): once claimed it's spent, and an unclaimed one
// that old means something failed, and the next opt-in sends a fresh one.
//
// Two Carloku service credentials, both bound to the bots app, for the same
// reason the create path has two: the sidecar doors admit only `instance`,
// the bundle write only `operate`.
//
//	LCHAT_CARLOKU_BOTS_TOKEN            operate,  app eleven-bots ("cloud-bots-config")
//	LCHAT_CARLOKU_BOTS_PROVISION_TOKEN  instance, app eleven-bots ("cloud-bots-provision")
//
// E2EE is unchanged: the invite is a fresh-identity claim secret (nothing
// wrapped in it), the bot makes its own keypair, and bot code still runs
// only in the sidecar, never in the space's server or in cloud.

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"

	"lchat/internal/envvar"
	"lchat/internal/httpjson"
)

// botInviteMaxAge is how long a sealed invite stays in the bots bundle before
// the sweep unsets it. A sidecar claims within a minute or two of its create.
const botInviteMaxAge = time.Hour

// carlokuBots is the pair of credentials on the bots app; nil = off.
type carlokuBots struct {
	config *carlokuClient // operate: the bots app's default bundle
	prov   *carlokuClient // instance: the sidecar doors
}

// newCarlokuBotsFromEnv: both tokens or neither. One without the other is
// an error, and cloud keeps bots off (and says so) rather than half-on.
func newCarlokuBotsFromEnv() (*carlokuBots, error) {
	cfg := strings.TrimSpace(os.Getenv("LCHAT_CARLOKU_BOTS_TOKEN"))
	prov := strings.TrimSpace(os.Getenv("LCHAT_CARLOKU_BOTS_PROVISION_TOKEN"))
	if cfg == "" && prov == "" {
		return nil, nil
	}
	if cfg == "" || prov == "" {
		return nil, errors.New("bots on Carloku need both LCHAT_CARLOKU_BOTS_TOKEN (operate) and LCHAT_CARLOKU_BOTS_PROVISION_TOKEN (instance), bound to the bots app")
	}
	mk := func(tok string) *carlokuClient {
		return &carlokuClient{
			base:    strings.TrimRight(envvar.Or("LCHAT_CARLOKU_CONSOLE", "https://console.carloku.com"), "/"),
			account: envvar.Or("LCHAT_CARLOKU_ACCOUNT", "bdr"), // the sqid: see newCarlokuFromEnv
			app:     envvar.Or("LCHAT_CARLOKU_BOTS_APP", "eleven-bots"),
			token:   tok,
			http:    &http.Client{Timeout: 20 * time.Second},
		}
	}
	return &carlokuBots{config: mk(cfg), prov: mk(prov)}, nil
}

// botInviteVar is the bundle name a sidecar named <label> reads its Eleven
// invite from (internal/bot/sidecar_carlos.go: upper-cased, '-' → '_').
func botInviteVar(label string) string {
	return "LCHAT_ELEVEN_INVITE_" + strings.ToUpper(strings.ReplaceAll(label, "-", "_"))
}

// An invite secret is 16 random bytes, base64url (e2ee.RandomSecret). Checked
// so nothing else a caller sends can land in the bots bundle.
var botInviteRE = regexp.MustCompile(`^[A-Za-z0-9_-]{16,64}$`)

// ---- the sidecar doors -----------------------------------------------------

func (c *carlokuClient) sidecarsURL(name string) string {
	u := c.base + "/api/cli/apps/" + url.PathEscape(c.account) + "/" + url.PathEscape(c.app) + "/sidecars"
	if name != "" {
		u += "/" + url.PathEscape(name)
	}
	return u
}

func (c *carlokuClient) sidecarExists(name string) (bool, error) {
	err := c.do("GET", c.sidecarsURL(name), nil, nil)
	if carlokuStatus(err) == http.StatusNotFound {
		return false, nil
	}
	return err == nil, err
}

// errCarlokuSidecarConflict: the create was refused with a 409 that isn't the
// plan cap: the sidecar already exists, or its name still holds a deleted
// sidecar's data. The caller looks again to tell which.
var errCarlokuSidecarConflict = errors.New("carloku: sidecar name taken")

// createSidecar writes the sidecar record. No channel and no region: the
// app's sidecar manifest (`carlos sidecars enable`) and its fleet placement
// decide both, as they did for the sidecars made by hand.
func (c *carlokuClient) createSidecar(name string) error {
	err := c.do("POST", c.sidecarsURL(""), map[string]any{"name": name}, nil)
	var ce *carlokuError
	if errors.As(err, &ce) {
		switch {
		case ce.Status == http.StatusServiceUnavailable || (ce.Status == http.StatusConflict && ce.Code == "cap"):
			return errCarlokuNoCapacity
		case ce.Status == http.StatusConflict:
			return fmt.Errorf("%w: %s", errCarlokuSidecarConflict, ce.Msg)
		}
	}
	return err
}

// deleteSidecar retires the record; already gone is success.
func (c *carlokuClient) deleteSidecar(name string) error {
	err := c.doMsg("DELETE", c.sidecarsURL(name), "cloud: space deleted", nil, nil)
	if carlokuStatus(err) == http.StatusNotFound {
		return nil
	}
	return err
}

// unsetVars removes keys from one bundle, only if it is still at ifVersion
// ("" = unconditionally). Keys already absent are no-ops on the console.
func (c *carlokuClient) unsetVars(environment, ifVersion, message string, keys []string) error {
	body := map[string]any{"environment": environment, "unset": keys, "message": message}
	if ifVersion != "" {
		body["if_version"] = ifVersion
	}
	return c.do("PUT", c.configURL(""), body, nil)
}

// ---- the opt-in ------------------------------------------------------------

// aiOptInCarloku answers a Carloku space's opt-in. invite is the space's
// freshly minted Eleven invite ("" from a space that already has its Eleven,
// or an older space). The answer's invite_used tells the space whether to
// keep the bot member it minted; anything but true, it removes it.
func (s *server) aiOptInCarloku(w http.ResponseWriter, id int64, host, invite string) {
	if s.bots == nil {
		// Not configured: say so rather than pretend. The space removes its
		// unused invite and asks again on its next flip to on.
		log.Printf("cloud: ai-optin %s: bots on Carloku not configured — no sidecar provisioned", host)
		httpjson.Write(w, http.StatusNotImplemented, map[string]any{"error": "not_yet",
			"detail": "AI for spaces on Carloku isn't available yet"})
		return
	}
	label := carlokuLabel(host)
	fail := func(status int, code string, why error) {
		log.Printf("cloud: ai-optin %s: %v", host, why)
		httpjson.Write(w, status, map[string]any{"error": code, "invite_used": false})
	}
	// A sidecar derives its space from its own name plus the bots bundle's
	// LCHAT_SPACE_DOMAIN. A space elsewhere (a custom domain) would get a bot
	// dialling the wrong host, so refuse rather than make one.
	def, err := s.bots.config.bundle("")
	if err != nil {
		fail(http.StatusBadGateway, "provisioning_failed", fmt.Errorf("read the bots bundle: %w", err))
		return
	}
	domain := ""
	for _, v := range def.Vars {
		if v.Key == "LCHAT_SPACE_DOMAIN" && v.Kind == "env" {
			domain = strings.Trim(v.Value, ".")
		}
	}
	if domain == "" || host != label+"."+domain {
		fail(http.StatusConflict, "unsupported_host", fmt.Errorf("the bots app serves *.%s; %s isn't one (a sidecar would dial the wrong host)", domain, host))
		return
	}
	exists, err := s.bots.prov.sidecarExists(label)
	if err != nil {
		fail(http.StatusBadGateway, "provisioning_failed", fmt.Errorf("read sidecar %s: %w", label, err))
		return
	}
	if invite == "" {
		if exists {
			httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "detail": "sidecar already running", "invite_used": false})
			return
		}
		fail(http.StatusBadRequest, "invite_required", errors.New("no sidecar yet and no Eleven invite sent (an older space binary?)"))
		return
	}
	if !botInviteRE.MatchString(invite) {
		fail(http.StatusBadRequest, "bad_invite", errors.New("the invite isn't an invite secret"))
		return
	}
	key := botInviteVar(label)
	// Sealed into the default bundle every bot sidecar reads; this restarts
	// them, the same as `ops carloku bots` does. Written even when the sidecar
	// exists: one that never claimed (a lost invite) picks this one up on
	// the restart.
	if err := s.bots.config.setVars("", "", "cloud: Eleven invite for "+label, nil, map[string]string{key: invite}); err != nil {
		fail(http.StatusBadGateway, "provisioning_failed", fmt.Errorf("seal the invite: %w", err))
		return
	}
	if err := s.db.setBotInviteAt(id, time.Now().Unix()); err != nil {
		log.Printf("cloud: ai-optin %s: record the invite: %v (the sweep won't unset it; harmless once claimed)", host, err)
	}
	undo := func() {
		if err := s.bots.config.unsetVars("", "", "cloud: Eleven invite withdrawn", []string{key}); err != nil {
			log.Printf("cloud: ai-optin %s: unset the invite: %v (the sweep retries)", host, err)
			return
		}
		_ = s.db.setBotInviteAt(id, 0)
	}
	detail := "invite refreshed for the running sidecar"
	if !exists {
		switch err := s.bots.prov.createSidecar(label); {
		case err == nil:
			detail = "sidecar created"
		case errors.Is(err, errCarlokuNoCapacity):
			undo()
			fail(http.StatusServiceUnavailable, "at_capacity", fmt.Errorf("no room for another sidecar: %w", err))
			return
		case errors.Is(err, errCarlokuSidecarConflict):
			// A concurrent opt-in made it (keep the invite: the bundle holds
			// one of the two, and that sidecar reads it), or the name holds a
			// deleted sidecar's data (nothing will read it: undo).
			if again, _ := s.bots.prov.sidecarExists(label); again {
				detail = "sidecar created by a concurrent request"
				break
			}
			undo()
			fail(http.StatusConflict, "provisioning_failed", err)
			return
		default:
			undo()
			fail(http.StatusBadGateway, "provisioning_failed", fmt.Errorf("create sidecar %s: %w", label, err))
			return
		}
	}
	log.Printf("cloud: ai-optin %s — %s (%s on %s)", host, detail, label, s.bots.prov.app)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "detail": detail, "invite_used": true})
}

// readOptInInvite reads the opt-in body's invite. An older space sends no
// body at all; that reads as no invite, never an error.
func readOptInInvite(r *http.Request) string {
	var body struct {
		ElevenInvite string `json:"eleven_invite"`
	}
	_ = json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&body)
	return strings.TrimSpace(body.ElevenInvite)
}

// ---- cleanup ---------------------------------------------------------------

// sweepBotInvites unsets every sealed invite older than botInviteMaxAge in one
// conditional write (one restart of the bot sidecars, not one per space). A
// write that lands in between moves the bundle's version, the unset is
// refused, and the next sweep tries again.
func (s *server) sweepBotInvites(now time.Time) {
	if s.bots == nil {
		return
	}
	due, err := s.db.botInvitesBefore(now.Add(-botInviteMaxAge).Unix())
	if err != nil {
		log.Printf("cloud: bot invites: ledger query: %v", err)
		return
	}
	if len(due) == 0 {
		return
	}
	def, err := s.bots.config.bundle("")
	if err != nil {
		log.Printf("cloud: bot invites: read the bots bundle: %v (next sweep)", err)
		return
	}
	keys := make([]string, 0, len(due))
	for _, host := range due {
		keys = append(keys, botInviteVar(carlokuLabel(host)))
	}
	if err := s.bots.config.unsetVars("", def.Version, "cloud: spent Eleven invites", keys); err != nil {
		log.Printf("cloud: bot invites: unset %d: %v (next sweep)", len(keys), err)
		return
	}
	for id := range due {
		_ = s.db.setBotInviteAt(id, 0)
	}
	log.Printf("cloud: bot invites: unset %d spent invite(s)", len(keys))
}

// deleteBotSidecar retires a deleted space's bot sidecar and any invite it
// still has in the bundle. Best effort: a sidecar left behind only keeps
// failing to reach a space that's gone, and is logged.
func (s *server) deleteBotSidecar(host string) {
	if s.bots == nil {
		return
	}
	label := carlokuLabel(host)
	if err := s.bots.prov.deleteSidecar(label); err != nil {
		log.Printf("cloud: carloku delete %s: bot sidecar: %v (delete it by hand: carlos sidecars)", host, err)
	}
	// Only when there is one: every write to that bundle restarts every bot
	// sidecar.
	def, err := s.bots.config.bundle("")
	if err != nil {
		log.Printf("cloud: carloku delete %s: read the bots bundle: %v", host, err)
		return
	}
	key := botInviteVar(label)
	for _, v := range def.Vars {
		if v.Key == key {
			if err := s.bots.config.unsetVars("", def.Version, "cloud: space deleted", []string{key}); err != nil {
				log.Printf("cloud: carloku delete %s: unset its bot invite: %v", host, err)
			}
			return
		}
	}
}
