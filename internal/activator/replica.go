// 🤖 Package activator is a SPIKE (issue #550 Part 4 v2): validate that
// litestream v0.5.x can be embedded as a Go library — no cgo, pure
// modernc.org/sqlite — and that its S3 lease (lock.json via conditional
// writes) gives us loud single-writer mutual exclusion for instance
// hibernation. Not production code; the findings report is the deliverable.
package activator

import (
	"context"
	"fmt"
	"sync"
	"time"

	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/benbjohnson/litestream"
	lss3 "github.com/benbjohnson/litestream/s3"
)

// LeaseTTL is deliberately short for the spike so expiry behaviour is
// observable in tests; production would tune this (litestream's own default
// is 30s with renewal well inside the TTL).
const LeaseTTL = 30 * time.Second

// LeasedReplicator couples an exclusive S3 lease with a running litestream
// replication of one SQLite database to the same S3 prefix. The lease is
// acquired *before* replication starts and renewed on a ticker; Close stops
// replication and releases the lease.
type LeasedReplicator struct {
	leaser *lss3.Leaser
	store  *litestream.Store
	db     *litestream.DB

	mu    sync.Mutex
	lease *litestream.Lease

	cancelRenew context.CancelFunc
	renewDone   chan struct{}
	renewErr    error // set if a renewal ever fails (leadership lost)
}

// ReplicateWithLease acquires the single-writer lease at
// s3://bucket/prefix/lock.json and, only if that succeeds, starts litestream
// replication of dbPath to s3://bucket/prefix. If another process holds the
// lease it fails LOUDLY with a *litestream.LeaseExistsError (check with
// errors.As) — this is the signal the activator reacts to.
func ReplicateWithLease(ctx context.Context, dbPath, bucket, prefix, region string) (*LeasedReplicator, error) {
	// The leaser wants a ready-made S3 client (unlike the replica client,
	// which builds its own). Default AWS credential chain.
	cfg, err := awsconfig.LoadDefaultConfig(ctx, awsconfig.WithRegion(region))
	if err != nil {
		return nil, fmt.Errorf("load aws config: %w", err)
	}

	leaser := lss3.NewLeaser()
	leaser.SetClient(awss3.NewFromConfig(cfg))
	leaser.Bucket = bucket
	leaser.Path = prefix // lock lives at <prefix>/lock.json, colocated with the replica
	leaser.TTL = LeaseTTL

	lease, err := leaser.AcquireLease(ctx)
	if err != nil {
		// Includes *litestream.LeaseExistsError when someone else holds it.
		return nil, fmt.Errorf("acquire lease: %w", err)
	}

	// Lease held — start replication.
	db := litestream.NewDB(dbPath)
	client := lss3.NewReplicaClient()
	client.Bucket = bucket
	client.Path = prefix
	client.Region = region
	db.Replica = litestream.NewReplicaWithClient(db, client)

	store := litestream.NewStore([]*litestream.DB{db}, litestream.DefaultCompactionLevels)
	if err := store.Open(ctx); err != nil {
		_ = leaser.ReleaseLease(ctx, lease)
		return nil, fmt.Errorf("open litestream store: %w", err)
	}

	r := &LeasedReplicator{leaser: leaser, store: store, db: db, lease: lease}

	// Renew inside the TTL; a failed renewal means we lost the lease
	// (someone else may take over after expiry) — record it so the caller
	// can notice and stand down.
	renewCtx, cancel := context.WithCancel(context.Background())
	r.cancelRenew = cancel
	r.renewDone = make(chan struct{})
	go func() {
		defer close(r.renewDone)
		t := time.NewTicker(LeaseTTL / 3)
		defer t.Stop()
		for {
			select {
			case <-renewCtx.Done():
				return
			case <-t.C:
				r.mu.Lock()
				cur := r.lease
				r.mu.Unlock()
				renewed, err := r.leaser.RenewLease(renewCtx, cur)
				r.mu.Lock()
				if err != nil {
					r.renewErr = err
				} else {
					r.lease = renewed
				}
				r.mu.Unlock()
				if err != nil {
					return
				}
			}
		}
	}()

	return r, nil
}

// SyncAndWait forces a full sync of the database to the replica and blocks
// until the remote position catches up — used by tests to make replication
// observable without waiting on monitor intervals.
func (r *LeasedReplicator) SyncAndWait(ctx context.Context) error {
	return r.db.SyncAndWait(ctx)
}

// Err reports whether lease renewal has failed (leadership lost).
func (r *LeasedReplicator) Err() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.renewErr
}

// Close stops replication (final sync included via litestream's DB.Close)
// and releases the lease so the next claimant can acquire immediately.
func (r *LeasedReplicator) Close(ctx context.Context) error {
	r.cancelRenew()
	<-r.renewDone

	err := r.store.Close(ctx)

	r.mu.Lock()
	lease := r.lease
	r.mu.Unlock()
	if lease != nil {
		if e := r.leaser.ReleaseLease(ctx, lease); e != nil && err == nil {
			err = e
		}
	}
	return err
}
