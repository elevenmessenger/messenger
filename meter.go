package main

// The storage meter (#668 slice 1): how many bytes each cloud-provisioned
// space occupies, measured server-side and shown to members — no enforcement
// (that's #561, and its quota numbers want this data first).
//
// Metering only what ciphertext exposes: an instance's bytes are its DB files
// plus its attachment blobs, all opaque. Nothing here reads content, and
// nothing here ever WAKES a space — measurement is pure filesystem metadata,
// so a sweep over a fleet of hibernating instances stays free.
//
// Split like the reaper: the measuring half runs in controld (root, owns
// /data), the sweeping half in the cloud service (unprivileged, owns the
// ledger), joined by the existing stats endpoint.

import (
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// ---- measuring (controld-side, root) -------------------------------------------

// storageBytesForDB sums the on-disk footprint of an instance rooted at its DB
// path: the SQLite files (db, -wal, -shm) plus the attachment blob dir
// (<db-sans-ext>-blobs/, the disk blobStore's layout — db.go). Pure but for
// the filesystem, so it's directly testable.
//
// Slice-1 honesty: a hibernating space whose local copy has been cleaned away
// measures as only what remains on disk; measuring the S3 prefix instead is
// follow-up work in #668. Today the activator keeps local copies, so this is
// the fleet's truth in practice.
func storageBytesForDB(dbPath string) int64 {
	var total int64
	for _, suffix := range []string{"", "-wal", "-shm"} {
		if info, err := os.Stat(dbPath + suffix); err == nil {
			total += info.Size()
		}
	}
	blobDir := strings.TrimSuffix(dbPath, filepath.Ext(dbPath)) + "-blobs"
	_ = filepath.WalkDir(blobDir, func(_ string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil // unreadable entries just don't count; never fail a sweep
		}
		if info, err := d.Info(); err == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}

// instanceStorageBytes measures one hosted instance.
func instanceStorageBytes(host string) int64 {
	return storageBytesForDB(filepath.Join(instanceDataDir, host+".db"))
}

// ---- sweeping (cloud-side) ------------------------------------------------------

// meterLoop refreshes every ledger space's storage_bytes on an interval.
// Enabled by default (interval <= 0 disables): the meter is harmless metadata
// and members should see their usage without an operator opting in.
func (s *cloudServer) meterLoop(interval time.Duration) {
	if interval <= 0 {
		return
	}
	log.Printf("cloud: storage meter on — sweeping every %s", interval)
	for {
		s.meterOnce()
		time.Sleep(interval)
	}
}

// meterOnce asks controld for each finalized space's byte count and records
// it. A stats error skips that space (its last reading stands, metered_at
// shows the staleness); the sweep never fails as a whole.
func (s *cloudServer) meterOnce() (metered int) {
	spaces, err := s.db.allFinalizedSpaces()
	if err != nil {
		log.Printf("cloud: meter: ledger query: %v", err)
		return 0
	}
	now := time.Now().Unix()
	for _, sp := range spaces {
		st, err := s.controlStats(sp.Host)
		if err != nil {
			log.Printf("cloud: meter: skip %s (stats unavailable): %v", sp.Host, err)
			continue
		}
		if err := s.db.setStorageBytes(sp.ID, st.StorageBytes, now); err != nil {
			log.Printf("cloud: meter: record %s: %v", sp.Host, err)
			continue
		}
		metered++
	}
	if metered > 0 {
		log.Printf("cloud: meter: refreshed %d space(s)", metered)
	}
	return metered
}
