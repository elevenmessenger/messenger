// 🤖 Starting the disk → S3 migration sweep (internal/blobstore/migrate.go)
// when a space runs with the S3 blob store on.

package messenger

import (
	"log"

	"lchat/internal/blobstore"
)

// s3StoreOf finds the S3 primary under whatever the DB's store is — bare, or
// wrapped by the mirror — or nil when uploads are disk-only.
func s3StoreOf(b blobstore.Store) *blobstore.S3 {
	switch s := b.(type) {
	case *blobstore.S3:
		return s
	case *mirroredBlobStore:
		if p, ok := s.primary.(*blobstore.S3); ok {
			return p
		}
	}
	return nil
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
			n, err := store.MigrateDiskOnce(32)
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
			log.Printf("blobs: disk→s3 migration: moved %d pre-flip blob(s) into %s", total, store.Location())
		}
	}()
}
