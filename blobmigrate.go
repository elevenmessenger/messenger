// 🤖 The disk → S3 migration sweep (#550 Phase 2): once a space runs with the
// S3 blob store on, every attachment uploaded before the flip still lives only
// in the <db>-blobs dir on whichever box ran the space. That dir is the S3
// store's read fallback, so nothing breaks — but the bytes exist on one disk,
// with no backup, and they don't follow the space to another box. (They
// didn't: kepler's reinstall on 2026-11-06 took five attachments with it.)
//
// The sweep copies each disk-only blob into the store, confirms the object is
// there at the right size, and only then moves the disk copy into a
// .migrated/ subdir — out of the fallback's sight, still recoverable by hand.
// Idempotent and order-free like the mirror sweep: a crash mid-pass leaves a
// blob either still in the dir (copied again next pass, a harmless overwrite
// of identical write-once ciphertext) or already retired. Runs once per
// process start, which for a hibernating space means at its next wake: new
// uploads go straight to S3, so the dir only ever shrinks.
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"

	awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
)

// migratedSubdir holds disk copies the sweep has confirmed in S3. Hidden from
// the disk store's open (ids never contain a slash), kept for recovery.
const migratedSubdir = ".migrated"

// s3StoreOf finds the S3 primary under whatever the DB's store is — bare, or
// wrapped by the mirror — or nil when uploads are disk-only.
func s3StoreOf(b blobStore) *s3BlobStore {
	switch s := b.(type) {
	case *s3BlobStore:
		return s
	case *mirroredBlobStore:
		if p, ok := s.primary.(*s3BlobStore); ok {
			return p
		}
	}
	return nil
}

// migrateDiskOnce moves up to limit disk-only blobs into S3 and returns how
// many it retired. Spool files (up.*.part) and dot-entries are never blobs.
func (s *s3BlobStore) migrateDiskOnce(limit int) (int, error) {
	disk, ok := s.fallback.(*diskBlobStore)
	if !ok {
		return 0, nil
	}
	entries, err := os.ReadDir(disk.dir)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	done := 0
	for _, e := range entries {
		if done >= limit {
			break
		}
		name := e.Name()
		if !e.Type().IsRegular() || strings.HasPrefix(name, ".") || strings.HasSuffix(name, ".part") {
			continue
		}
		if err := s.migrateOne(disk.dir, name); err != nil {
			return done, fmt.Errorf("%s: %w", name, err)
		}
		done++
	}
	return done, nil
}

func (s *s3BlobStore) migrateOne(dir, id string) error {
	src := filepath.Join(dir, id)
	f, err := os.Open(src)
	if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	size := st.Size()
	ctx, cancel := context.WithTimeout(context.Background(), s3BlobTimeout)
	defer cancel()
	key := s.key(id)
	// Already there at the right size (a pass that crashed after the PUT):
	// skip the upload, just retire the disk copy.
	if !s.hasObject(ctx, key, size) {
		if _, err := s.client.PutObject(ctx, &awss3.PutObjectInput{
			Bucket: &s.bucket, Key: &key, Body: f, ContentLength: &size,
		}); err != nil {
			return err
		}
		if !s.hasObject(ctx, key, size) {
			return fmt.Errorf("uploaded but not readable back at %d bytes — disk copy kept", size)
		}
	}
	if err := os.MkdirAll(filepath.Join(dir, migratedSubdir), 0o700); err != nil {
		return err
	}
	return os.Rename(src, filepath.Join(dir, migratedSubdir, id))
}

// hasObject: is key in the bucket at exactly size bytes? Any error reads as
// "no" — the caller then uploads (or refuses to retire), never the reverse.
func (s *s3BlobStore) hasObject(ctx context.Context, key string, size int64) bool {
	head, err := s.client.HeadObject(ctx, &awss3.HeadObjectInput{Bucket: &s.bucket, Key: &key})
	return err == nil && head.ContentLength != nil && *head.ContentLength == size
}

// startBlobMigrate drains the disk dir in the background at startup. A failed
// pass logs and stops; the next process start (the next wake) resumes it.
func (s *Server) startBlobMigrate() {
	store := s3StoreOf(s.db.blobs)
	if store == nil {
		return
	}
	go func() {
		total := 0
		for {
			n, err := store.migrateDiskOnce(32)
			total += n
			if err != nil {
				log.Printf("blobs: disk→s3 migration: %v (%d moved; resumes next start)", err, total)
				return
			}
			if n < 32 {
				break
			}
		}
		if total > 0 {
			log.Printf("blobs: disk→s3 migration: moved %d pre-flip blob(s) into s3://%s/%s", total, store.bucket, store.prefix)
		}
	}()
}
