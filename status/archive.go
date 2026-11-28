package main

// 🤖 The archive: every file the old status site published, kept whole.
//
// The old site was a public-read S3 bucket behind CloudFront, written by
// elevenbox's timers and by hand-uploaded prompt-registry builds. Moving the
// site must not lose any of it, so the app copies every object into its own
// database (gzip, plus the sha256 of the bytes as published) and keeps
// serving each one at its old path. Old links keep working after the DNS
// flip, and the ledgers below are rebuilt from these copies.
//
// The bucket refuses anonymous listing, so archive-keys.txt is the list of
// keys to copy, written once by an operator with bucket access (`ops carloku
// status archive-keys`). The import reads each key over plain public HTTPS
// from the bucket's own address, not status.elevenmessenger.com, so it still
// works after the flip. It skips keys it already holds, except the few files
// elevenbox still rewrites (refreshKeys), and stops at a deadline: a tick
// that runs out of time leaves the rest for the next one.

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"net/http"
	"path"
	"strings"
	"sync"
	"time"
)

//go:embed archive-keys.txt
var archiveKeysTxt string

// refreshKeys are rewritten on the old site while elevenbox still runs, so
// every import fetches them again. Everything else is frozen.
var refreshKeys = map[string]bool{
	"ssh-sessions.json": true, "ssh-entries.json": true, "ssh-operators.json": true,
	"fleet.json": true, "hardening.json": true, "books.json": true,
}

const maxArchiveObject = 64 << 20 // the largest transcript is ~18 MB

func archiveKeys() []string {
	var out []string
	for _, l := range strings.Split(archiveKeysTxt, "\n") {
		l = strings.TrimSpace(l)
		if l == "" || strings.HasPrefix(l, "#") || strings.Contains(l, "..") {
			continue
		}
		out = append(out, l)
	}
	return out
}

func (db *DB) haveArchive(p string) bool {
	var n int
	_ = db.sql.QueryRow(`SELECT COUNT(*) FROM archive WHERE path=?`, p).Scan(&n)
	return n > 0
}

func (db *DB) putArchive(p string, body []byte, now time.Time) error {
	var buf bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&buf, gzip.BestCompression)
	zw.Write(body)
	zw.Close()
	sum := sha256.Sum256(body)
	_, err := db.sql.Exec(`INSERT INTO archive(path,ctype,gz,sha256,bytes,fetched) VALUES(?,?,?,?,?,?)
		ON CONFLICT(path) DO UPDATE SET ctype=excluded.ctype, gz=excluded.gz, sha256=excluded.sha256, bytes=excluded.bytes, fetched=excluded.fetched`,
		p, contentType(p), buf.Bytes(), hex.EncodeToString(sum[:]), len(body), now.Unix())
	return err
}

// archiveBytes returns the uncompressed bytes of an archived file.
func (db *DB) archiveBytes(p string) ([]byte, bool) {
	var gz []byte
	if db.sql.QueryRow(`SELECT gz FROM archive WHERE path=?`, p).Scan(&gz) != nil {
		return nil, false
	}
	b, err := gunzip(gz)
	return b, err == nil
}

func gunzip(gz []byte) ([]byte, error) {
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return nil, err
	}
	defer zr.Close()
	return io.ReadAll(io.LimitReader(zr, maxArchiveObject))
}

func contentType(p string) string {
	switch path.Ext(p) {
	case ".jsonl":
		return "application/x-ndjson; charset=utf-8"
	case ".json":
		return "application/json; charset=utf-8"
	case ".html":
		return "text/html; charset=utf-8"
	case ".js":
		return "text/javascript; charset=utf-8"
	case ".css":
		return "text/css; charset=utf-8"
	}
	if t := mime.TypeByExtension(path.Ext(p)); t != "" {
		return t
	}
	return "application/octet-stream"
}

type importReport struct {
	Fetched, Skipped, Failed int
	Complete                 bool
}

// importArchive copies the old site's objects in, four at a time, until it
// has them all or the context ends.
func (s *Server) importArchive(ctx context.Context) importReport {
	keys := archiveKeys()
	var rep importReport
	var mu sync.Mutex
	work := make(chan string)
	var wg sync.WaitGroup
	for w := 0; w < 4; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for k := range work {
				err := s.fetchArchive(ctx, k)
				mu.Lock()
				if err != nil {
					rep.Failed++
					if ctx.Err() == nil {
						log.Printf("status: import %s: %v", k, err)
					}
				} else {
					rep.Fetched++
				}
				mu.Unlock()
			}
		}()
	}
	for _, k := range keys {
		if ctx.Err() != nil {
			break
		}
		if !refreshKeys[k] && s.db.haveArchive(k) {
			rep.Skipped++
			continue
		}
		select {
		case work <- k:
		case <-ctx.Done():
		}
	}
	close(work)
	wg.Wait()
	missing := 0
	for _, k := range keys {
		if !s.db.haveArchive(k) {
			missing++
		}
	}
	rep.Complete = missing == 0
	s.db.set("import.complete", fmt.Sprint(rep.Complete))
	s.db.set("import.missing", fmt.Sprint(missing))
	s.db.setTime("import.last", s.now())
	return rep
}

func (s *Server) fetchArchive(ctx context.Context, key string) error {
	if s.cfg.archiveURL == "" {
		return errors.New("no archive source (LCHAT_STATUS_ARCHIVE_URL)")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(s.cfg.archiveURL, "/")+"/"+escapeKey(key), nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "eleven-status/"+buildVersion+" import")
	resp, err := s.archiveClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxArchiveObject+1))
	if err != nil {
		return err
	}
	if len(body) > maxArchiveObject {
		return errors.New("too large")
	}
	return s.db.putArchive(key, body, s.now())
}

func escapeKey(k string) string {
	parts := strings.Split(k, "/")
	for i, p := range parts {
		parts[i] = strings.ReplaceAll(strings.ReplaceAll(p, "%", "%25"), " ", "%20")
	}
	return strings.Join(parts, "/")
}

// ---- integrity: are the published files still the files that were published? --

// checkIntegrity compares every file named in a contributor's
// manifest.sha256.json (written when the registry published it) with the
// bytes the archive holds now, recomputing each hash from the stored copy.
func (s *Server) checkIntegrity() (files, bad, missing int) {
	rows, err := s.db.sql.Query(`SELECT path FROM archive WHERE path LIKE 'prompts/%/manifest.sha256.json'`)
	if err != nil {
		return
	}
	var manifests []string
	for rows.Next() {
		var p string
		if rows.Scan(&p) == nil {
			manifests = append(manifests, p)
		}
	}
	rows.Close()
	for _, mp := range manifests {
		b, ok := s.db.archiveBytes(mp)
		if !ok {
			continue
		}
		var m struct {
			Files map[string]string `json:"files"`
		}
		if json.Unmarshal(b, &m) != nil {
			bad++
			continue
		}
		dir := path.Dir(mp)
		for name, want := range m.Files {
			files++
			body, ok := s.db.archiveBytes(dir + "/" + name)
			if !ok {
				missing++
				continue
			}
			sum := sha256.Sum256(body)
			if "sha256:"+hex.EncodeToString(sum[:]) != want {
				bad++
				log.Printf("status: integrity: %s/%s does not match its published hash", dir, name)
			}
		}
	}
	s.db.setTime("integrity.at", s.now())
	s.db.set("integrity", fmt.Sprintf("%d %d %d", files, bad, missing))
	return
}

type integrity struct {
	At                  time.Time
	Files, Bad, Missing int
	Checked             bool
}

func (s *Server) integrityState() integrity {
	var in integrity
	in.At = s.db.getTime("integrity.at")
	if _, err := fmt.Sscanf(s.db.get("integrity"), "%d %d %d", &in.Files, &in.Bad, &in.Missing); err == nil && !in.At.IsZero() {
		in.Checked = true
	}
	return in
}

// serveArchive answers a GET for an archived path, gzip as stored when the
// client takes it.
func (s *Server) serveArchive(w http.ResponseWriter, r *http.Request, p string) bool {
	var gz []byte
	var ctype, sum string
	if s.db.sql.QueryRow(`SELECT gz, ctype, sha256 FROM archive WHERE path=?`, p).Scan(&gz, &ctype, &sum) != nil {
		return false
	}
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("ETag", `"`+sum[:16]+`"`)
	w.Header().Set("Cache-Control", "public, max-age=300")
	w.Header().Set("Vary", "Accept-Encoding")
	if r.Header.Get("If-None-Match") == `"`+sum[:16]+`"` {
		w.WriteHeader(http.StatusNotModified)
		return true
	}
	if strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		w.Write(gz)
		return true
	}
	b, err := gunzip(gz)
	if err != nil {
		http.Error(w, "archived copy unreadable", http.StatusInternalServerError)
		return true
	}
	w.Write(b)
	return true
}
