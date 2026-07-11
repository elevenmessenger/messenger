// 🤖 Mesh membership heartbeats (issue #550 Part 4 v2, Phase 3 — "the
// activator mesh"). Boxes learn who's alive from the bucket itself: each live
// box PUTs one object under a shared members prefix on an interval, LISTs the
// prefix to see its peers, and DELETEs its object on drain. S3 was chosen over
// gossip (memberlist) deliberately: the bucket is already the mesh's shared
// substrate — the leases and replicas live there — so membership needs no new
// ports or protocols between boxes, which may not even share a network (the
// current prod box plus a future AWS pool). Membership changes are rare
// events; a ~15s poll is plenty.
//
// The KEY is the record: an object key is base64url(peer URL), so one LIST —
// no per-member GETs — yields the whole membership, and LastModified (the
// bucket's clock, not the writer's) is the liveness timestamp, so writer
// clock skew never enters the staleness judgement. The body duplicates the
// URL as JSON purely for operators poking at the bucket. On a versioned
// bucket the beats churn noncurrent versions; the standard keep-N lifecycle
// prunes them.

package activator

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"path"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
)

// Heartbeat is one box's liveness record in the mesh membership prefix.
type Heartbeat struct {
	Peer     string    // the box's peer base URL — its mesh identity
	LastSeen time.Time // the object's S3 LastModified — the bucket's clock
}

// HeartbeatStore reads and writes box heartbeats under s3://bucket/prefix/.
type HeartbeatStore struct {
	client *awss3.Client
	bucket string
	prefix string
}

// NewHeartbeatStore builds a store on the default AWS credential chain, like
// AcquireLease. Region may be empty; the chain resolves it.
func NewHeartbeatStore(ctx context.Context, bucket, prefix, region string) (*HeartbeatStore, error) {
	var opts []func(*awsconfig.LoadOptions) error
	if region != "" {
		opts = append(opts, awsconfig.WithRegion(region))
	}
	cfg, err := awsconfig.LoadDefaultConfig(ctx, opts...)
	if err != nil {
		return nil, fmt.Errorf("load aws config: %w", err)
	}
	return &HeartbeatStore{
		client: awss3.NewFromConfig(cfg),
		bucket: bucket,
		prefix: strings.Trim(prefix, "/"),
	}, nil
}

// encodeHeartbeatKey / decodeHeartbeatKey turn a peer URL into an S3-safe key
// leaf and back (URLs carry '/' and ':', which would fake folder structure).
func encodeHeartbeatKey(peer string) string {
	return base64.RawURLEncoding.EncodeToString([]byte(peer))
}

func decodeHeartbeatKey(leaf string) (string, error) {
	b, err := base64.RawURLEncoding.DecodeString(leaf)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func (s *HeartbeatStore) key(peer string) string {
	return path.Join(s.prefix, encodeHeartbeatKey(peer))
}

// Put writes (or refreshes) this box's heartbeat. The write itself is the
// timestamp — LastModified advances on every beat.
func (s *HeartbeatStore) Put(ctx context.Context, peer string) error {
	body, err := json.Marshal(map[string]string{"peer": peer})
	if err != nil {
		return err
	}
	_, err = s.client.PutObject(ctx, &awss3.PutObjectInput{
		Bucket: aws.String(s.bucket),
		Key:    aws.String(s.key(peer)),
		Body:   bytes.NewReader(body),
	})
	return err
}

// List returns every heartbeat under the prefix. Objects whose key leaf isn't
// a decodable peer record are skipped — a foreign object in the prefix must
// never poison membership.
func (s *HeartbeatStore) List(ctx context.Context) ([]Heartbeat, error) {
	var out []Heartbeat
	p := awss3.NewListObjectsV2Paginator(s.client, &awss3.ListObjectsV2Input{
		Bucket: aws.String(s.bucket),
		Prefix: aws.String(s.prefix + "/"),
	})
	for p.HasMorePages() {
		page, err := p.NextPage(ctx)
		if err != nil {
			return nil, err
		}
		for _, obj := range page.Contents {
			peer, err := decodeHeartbeatKey(path.Base(aws.ToString(obj.Key)))
			if err != nil {
				continue
			}
			var last time.Time
			if obj.LastModified != nil {
				last = *obj.LastModified
			}
			out = append(out, Heartbeat{Peer: peer, LastSeen: last})
		}
	}
	return out, nil
}

// Delete removes this box's heartbeat — the FIRST step of a drain, before any
// checkpoint or lease release, so peers take over immediately.
func (s *HeartbeatStore) Delete(ctx context.Context, peer string) error {
	_, err := s.client.DeleteObject(ctx, &awss3.DeleteObjectInput{
		Bucket: aws.String(s.bucket),
		Key:    aws.String(s.key(peer)),
	})
	return err
}
