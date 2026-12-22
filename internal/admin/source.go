package admin

// 🤖 Where the figures come from: cloud's report (internal/cloudreport), the
// one thing this service reads. An answer is reused for a minute, and the last
// good one is kept in the database, so a page still opens (and says how old
// its figures are) while cloud is down.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"lchat/internal/cloudreport"
)

const reportFresh = time.Minute

type source struct {
	url, token string
	db         *store
	http       *http.Client

	mu   sync.Mutex
	last cloudreport.Report
	at   time.Time // when last was fetched
}

func newSource(cloudURL, token string, db *store) (*source, error) {
	if !strings.HasPrefix(cloudURL, "http") || token == "" {
		return nil, errors.New("LCHAT_ADMIN_CLOUD_URL and LCHAT_ADMIN_CLOUD_TOKEN must be cloud's address and its LCHAT_CLOUD_REPORT_TOKEN")
	}
	// Cloud may be asleep: waking it takes a few seconds.
	return &source{url: strings.TrimRight(cloudURL, "/") + cloudreport.Path, token: token, db: db,
		http: &http.Client{Timeout: 20 * time.Second}}, nil
}

// report is the latest figures. old is true when cloud couldn't be reached and
// these are the last ones it gave; err means there have never been any.
func (s *source) report(ctx context.Context, now time.Time) (rep cloudreport.Report, old bool, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.at.IsZero() && now.Sub(s.at) < reportFresh {
		return s.last, false, nil
	}
	rep, err = s.fetch(ctx)
	if err == nil {
		s.last, s.at = rep, now
		if err := s.db.saveReport(rep); err != nil {
			log.Printf("admin: keep the report: %v", err)
		}
		return rep, false, nil
	}
	log.Printf("admin: cloud's report: %v", err)
	if rep, ok := s.db.savedReport(); ok {
		return rep, true, nil
	}
	return rep, false, err
}

func (s *source) fetch(ctx context.Context) (cloudreport.Report, error) {
	var rep cloudreport.Report
	req, err := http.NewRequestWithContext(ctx, "GET", s.url, nil)
	if err != nil {
		return rep, err
	}
	req.Header.Set("Authorization", "Bearer "+s.token)
	res, err := s.http.Do(req)
	if err != nil {
		return rep, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return rep, fmt.Errorf("cloud answered %d", res.StatusCode)
	}
	err = json.NewDecoder(io.LimitReader(res.Body, 32<<20)).Decode(&rep)
	return rep, err
}

func (db *store) saveReport(rep cloudreport.Report) error {
	raw, err := json.Marshal(rep)
	if err != nil {
		return err
	}
	_, err = db.sql.Exec(`INSERT INTO settings (key, value) VALUES ('report', ?)
		ON CONFLICT (key) DO UPDATE SET value = excluded.value`, raw)
	return err
}

func (db *store) savedReport() (rep cloudreport.Report, ok bool) {
	var raw []byte
	err := db.sql.QueryRow(`SELECT value FROM settings WHERE key = 'report'`).Scan(&raw)
	return rep, err == nil && json.Unmarshal(raw, &rep) == nil
}
