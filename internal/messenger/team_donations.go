package messenger

// Team donations use the existing billing account, but never assign an access
// level. Presentation (name + script) is instance-key-encrypted by the client;
// only payment policy is plaintext, so it can be enforced before minting.
import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	"lchat"
	"lchat/internal/httpjson"
	"lchat/internal/ratelimit"
	"lchat/internal/stripe"
)

type donationSettings struct {
	Enabled          bool   `json:"enabled"`
	OpenOnJoin       bool   `json:"open_on_join"`
	Currency         string `json:"currency"`
	DefaultMinor     int    `json:"default_minor"`
	MinimumMinor     int    `json:"minimum_minor"`
	PresentationBlob string `json:"presentation_blob"`
}

func (s *Server) donationSettings() (donationSettings, error) {
	c := donationSettings{Currency: "eur", DefaultMinor: 1100, MinimumMinor: 100}
	raw, _, err := s.db.getConfig("team_donations")
	if err != nil {
		return c, err
	}
	if raw != "" {
		err = json.Unmarshal([]byte(raw), &c)
	}
	return c, err
}

// The publishable key must belong to the same platform as the secret key.
func (s *Server) donationKey() string {
	switch s.pay.(type) {
	case *stripeConnect:
		return strings.TrimSpace(os.Getenv("LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY"))
	case *stripePlatform:
		return strings.TrimSpace(os.Getenv("LCHAT_STRIPE_MANAGED_PUBLISHABLE_KEY"))
	}
	return ""
}
func (s *Server) donationsAvailable() bool {
	return s.pay != nil && s.pay.Configured() && strings.HasPrefix(s.donationKey(), "pk_") && donationPaymentOrigin() != ""
}
func (s *Server) getDonations(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.memberFor(w, r.URL.Query().Get("token")); !ok {
		return
	}
	c, err := s.donationSettings()
	if err != nil {
		httpjson.Error(w, 500, "couldn't load donations")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	httpjson.Write(w, 200, map[string]any{"settings": c, "available": s.donationsAvailable()})
}
func (s *Server) postDonationSettings(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token string `json:"token"`
		donationSettings
	}
	if json.NewDecoder(io.LimitReader(r.Body, 32<<10)).Decode(&req) != nil {
		httpjson.Error(w, 400, "invalid settings")
		return
	}
	if _, ok := s.tierAdmin(w, req.Token); !ok {
		return
	}
	c := req.donationSettings
	c.Currency = strings.ToLower(strings.TrimSpace(c.Currency))
	if !supportedCurrency(c.Currency) || c.MinimumMinor < 100 || c.DefaultMinor < c.MinimumMinor || c.DefaultMinor > stripe.MaxChargeMinor || len(c.PresentationBlob) > 24<<10 {
		httpjson.Error(w, 400, "choose EUR, USD or GBP, a minimum of at least 1.00, and a default at or above the minimum")
		return
	}
	if c.Enabled && !s.donationsAvailable() {
		httpjson.Error(w, 409, "connect Stripe and configure its publishable key and payment origin before enabling donations")
		return
	}
	raw, _ := json.Marshal(c)
	if s.db.setConfig("team_donations", string(raw)) != nil {
		httpjson.Error(w, 500, "couldn't save donations")
		return
	}
	httpjson.Write(w, 200, map[string]any{"ok": true})
}

var donationRequestID = regexp.MustCompile(`^[A-Za-z0-9_-]{16,80}$`)
var teamDonationMints = ratelimit.Window{Max: 60, Per: time.Minute}

func (s *Server) postDonationIntent(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token     string `json:"token"`
		Amount    int    `json:"amount_minor"`
		RequestID string `json:"request_id"`
	}
	if json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&req) != nil {
		httpjson.Error(w, 400, "invalid payment request")
		return
	}
	uid, ok := s.memberFor(w, req.Token)
	if !ok {
		return
	}
	c, err := s.donationSettings()
	if err != nil {
		httpjson.Error(w, 500, "couldn't load donations")
		return
	}
	if !c.Enabled || !s.donationsAvailable() {
		httpjson.Error(w, 409, "donations aren't available right now")
		return
	}
	if req.Amount < c.MinimumMinor || req.Amount > stripe.MaxChargeMinor || !donationRequestID.MatchString(req.RequestID) {
		httpjson.Error(w, 400, "invalid amount or payment request id")
		return
	}
	if !teamDonationMints.Allow(time.Now()) {
		httpjson.Error(w, 429, "please try again in a minute")
		return
	}
	form := url.Values{"amount": {strconv.Itoa(req.Amount)}, "currency": {c.Currency}, "payment_method_types[]": {"card"}, "metadata[donation]": {"1"}, "metadata[user_ref]": {uid}}
	var key, base, account, space string
	var client *http.Client
	switch p := s.pay.(type) {
	case *stripeConnect:
		key, base, client, account = p.key, p.apiBase, p.client, p.connectAccount()
		space = account
		form.Set("application_fee_amount", strconv.Itoa(onceFeeMinor(req.Amount)))
	case *stripePlatform:
		key, base, client, space = p.key, p.apiBase, p.client, p.expressAccount()
		form.Set("transfer_data[destination]", space)
		form.Set("transfer_data[amount]", strconv.Itoa(p.onceTransferMinor(req.Amount)))
	default:
		httpjson.Error(w, 409, "donations aren't available")
		return
	}
	form.Set("metadata[space_ref]", space)
	upstream, err := http.NewRequestWithContext(r.Context(), "POST", base+"/v1/payment_intents", strings.NewReader(form.Encode()))
	if err != nil {
		httpjson.Error(w, 502, "couldn't start payment")
		return
	}
	upstream.Header.Set("Authorization", "Bearer "+key)
	upstream.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	if account != "" {
		upstream.Header.Set("Stripe-Account", account)
	}
	// Retries of one click reuse the same intent; a changed amount gets a new
	// client request id. Scope to the space and member on the shared platform.
	upstream.Header.Set("Idempotency-Key", fmt.Sprintf("donation-%x", sha256.Sum256([]byte(space+":"+uid+":"+req.RequestID))))
	resp, err := client.Do(upstream)
	if err != nil {
		httpjson.Error(w, 502, "couldn't start payment; retry this request")
		return
	}
	defer resp.Body.Close()
	var body struct {
		ClientSecret string `json:"client_secret"`
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&body) != nil || resp.StatusCode != 200 || body.ClientSecret == "" {
		httpjson.Error(w, 502, "couldn't start payment; retry this request")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	httpjson.Write(w, 200, map[string]any{"client_secret": body.ClientSecret, "publishable_key": s.donationKey(), "account": account, "amount_minor": req.Amount, "currency": c.Currency, "payment_url": donationPaymentOrigin() + "/donations/pay"})
}

// Checkout must have its own origin: a path on the chat origin would still
// expose localStorage/IndexedDB to third-party payment scripts. The payment
// host serves ONLY these static assets, never chat, authentication or APIs.
func donationPaymentOrigin() string {
	raw := strings.TrimRight(strings.TrimSpace(os.Getenv("LCHAT_DONATION_PAYMENT_ORIGIN")), "/")
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil || u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return ""
	}
	return raw
}
func (s *Server) donationPaymentHost(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := donationPaymentOrigin()
		u, _ := url.Parse(origin)
		if origin == "" || !strings.EqualFold(r.Host, u.Host) {
			next.ServeHTTP(w, r)
			return
		}
		if r.Method != "GET" && r.Method != "HEAD" {
			http.NotFound(w, r)
			return
		}
		switch r.URL.Path {
		case "/donations/pay":
			s.donationPaymentPage(w, r)
		case "/static/donation-payment.js", "/static/donation-payment.css":
			b, err := lchat.Web.ReadFile("web" + r.URL.Path)
			if err != nil {
				http.NotFound(w, r)
				return
			}
			if strings.HasSuffix(r.URL.Path, ".js") {
				w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
			} else {
				w.Header().Set("Content-Type", "text/css; charset=utf-8")
			}
			_, _ = w.Write(b)
		default:
			http.NotFound(w, r)
		}
	})
}
func (s *Server) donationPaymentPage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self' https://js.stripe.com; frame-src https://js.stripe.com https://hooks.stripe.com; connect-src https://api.stripe.com https://*.stripe.com; img-src https://*.stripe.com data:; style-src 'self' 'unsafe-inline'; base-uri 'none'; form-action https://*.stripe.com; frame-ancestors 'none'")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	b, err := lchat.Web.ReadFile("web/pages/donation.html")
	if err != nil {
		httpjson.Error(w, 500, "payment page unavailable")
		return
	}
	_, _ = w.Write(b)
}
