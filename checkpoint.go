// checkpoint.go — tamper-evidence, part 1: chained, signed Merkle checkpoints
// over the append-only event journal (docs/tamper-evidence.md, issue #573).
//
// The message table mutates on purpose (edits UPDATE in place, unsend hard-
// DELETEs), so the unit of commitment is the event_journal: every insert /
// edit / delete appends a row in the same transaction (db.go). A background
// sweep periodically folds all new journal rows into a checkpoint: a Merkle
// root over the batch, a chain hash committing to the previous checkpoint,
// and an Ed25519 signature over the encoded payload (the release.go signed-
// manifest pattern — sign the base64 string, so there is no JSON
// canonicalization to get wrong).
//
// The signing key is NOT the security boundary — a malicious host runs the
// process and holds the seed. The property is chain continuity: a host can
// forge a fresh chain, but not one that both extends a head someone already
// witnessed (a client, the escrow replica) and omits what that head committed
// to. The seed therefore lives in a file NEXT TO the DB, not in it, so the
// escrow replica (which is the DB) never contains it.
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

// Domain separators: leaves, interior nodes, and the checkpoint chain must
// never be confusable with each other or with any other protocol hash.
const (
	ckptLeafDomain  = "lchat-ckpt-leaf\n"
	ckptNodeDomain  = "lchat-ckpt-node\n"
	ckptChainDomain = "lchat-ckpt-chain\n"
)

// How often the sweep looks for new journal rows, and how many rows go into
// one checkpoint at most (a busy backlog folds into several checkpoints).
const (
	checkpointInterval  = 5 * time.Minute
	checkpointBatchSize = 10000
)

// journalLeafHash is the canonical leaf encoding. Fields are newline-joined
// in fixed order; thread_id goes last so the one non-fixed-width field can't
// create an ambiguous boundary. Changing this encoding breaks every existing
// chain — it is wire format, not an implementation detail.
func journalLeafHash(r JournalRow) [32]byte {
	enc := ckptLeafDomain +
		strconv.FormatInt(r.Seq, 10) + "\n" +
		strconv.FormatInt(r.TS, 10) + "\n" +
		r.Kind + "\n" +
		strconv.FormatInt(r.MsgID, 10) + "\n" +
		r.BlobHash + "\n" +
		r.ThreadID
	return sha256.Sum256([]byte(enc))
}

// merkleRoot builds an RFC 6962-style tree: split at the largest power of two
// strictly less than n, recurse, hash the pair under the node domain. That
// shape keeps inclusion proofs (a later slice) standard. Must never be called
// with zero leaves — a checkpoint only exists because journal rows do.
func merkleRoot(leaves [][32]byte) [32]byte {
	if len(leaves) == 1 {
		return leaves[0]
	}
	k := 1
	for k*2 < len(leaves) {
		k *= 2
	}
	l, r := merkleRoot(leaves[:k]), merkleRoot(leaves[k:])
	return sha256.Sum256(append(append([]byte(ckptNodeDomain), l[:]...), r[:]...))
}

// chainHash commits a checkpoint to its predecessor. prevChain is "" for the
// genesis checkpoint. seq_to rides inside so two chains can't agree while
// disagreeing about how much history a head covers.
func chainHash(prevChain, root string, seqTo int64) string {
	enc := ckptChainDomain + prevChain + "\n" + root + "\n" + strconv.FormatInt(seqTo, 10)
	sum := sha256.Sum256([]byte(enc))
	return hex.EncodeToString(sum[:])
}

// ckptPayload is what gets signed. Like releaseManifest, the signature covers
// the base64 of this JSON — verify first, decode after.
type ckptPayload struct {
	SeqFrom   int64  `json:"seq_from"`
	SeqTo     int64  `json:"seq_to"`
	Root      string `json:"root"`       // hex Merkle root over leaves [seq_from..seq_to]
	PrevChain string `json:"prev_chain"` // hex chain of the predecessor ("" = genesis)
	Chain     string `json:"chain"`      // hex chainHash(prev_chain, root, seq_to)
	TS        int64  `json:"ts"`         // unix seconds, sign time
}

// signedCheckpoint mirrors release.go's signedManifest wire shape.
type signedCheckpoint struct {
	Payload string `json:"payload"` // base64(JSON ckptPayload)
	Sig     string `json:"sig"`     // base64(ed25519 sig over the payload STRING)
}

func signCheckpoint(priv ed25519.PrivateKey, p ckptPayload) (string, error) {
	body, err := json.Marshal(p)
	if err != nil {
		return "", err
	}
	b64 := base64.StdEncoding.EncodeToString(body)
	wrapper, err := json.Marshal(signedCheckpoint{
		Payload: b64,
		Sig:     base64.StdEncoding.EncodeToString(ed25519.Sign(priv, []byte(b64))),
	})
	return string(wrapper), err
}

// verifyCheckpoint checks the signature over the encoded payload string, then
// decodes. It verifies attribution, not history — recomputing roots against
// the journal and walking the chain is the verifier's job (see tests; clients
// and monitors get this in later slices).
func verifyCheckpoint(pub ed25519.PublicKey, wrapper string) (ckptPayload, error) {
	var sc signedCheckpoint
	if err := json.Unmarshal([]byte(wrapper), &sc); err != nil {
		return ckptPayload{}, err
	}
	sig, err := base64.StdEncoding.DecodeString(sc.Sig)
	if err != nil {
		return ckptPayload{}, err
	}
	if !ed25519.Verify(pub, []byte(sc.Payload), sig) {
		return ckptPayload{}, errors.New("bad checkpoint signature")
	}
	body, err := base64.StdEncoding.DecodeString(sc.Payload)
	if err != nil {
		return ckptPayload{}, err
	}
	var p ckptPayload
	if err := json.Unmarshal(body, &p); err != nil {
		return ckptPayload{}, err
	}
	if p.SeqFrom <= 0 || p.SeqTo < p.SeqFrom || p.Root == "" || p.Chain == "" {
		return ckptPayload{}, errors.New("malformed checkpoint payload")
	}
	return p, nil
}

// checkpointKey lazily loads (or mints) the per-instance signing key. An empty
// path means an ephemeral in-memory key — that only happens in tests; main()
// always sets a path (LCHAT_CHECKPOINT_KEY_FILE, default <db>.ckpt-key).
func (s *Server) checkpointKey() (ed25519.PrivateKey, error) {
	s.ckptOnce.Do(func() {
		if s.ckptKeyPath == "" {
			_, s.ckptKey, s.ckptKeyErr = ed25519.GenerateKey(rand.Reader)
			return
		}
		s.ckptKey, s.ckptKeyErr = loadOrCreateCheckpointKey(s.ckptKeyPath)
	})
	return s.ckptKey, s.ckptKeyErr
}

// loadOrCreateCheckpointKey reads a base64 Ed25519 seed from path, minting one
// on first use. Same storage shape as the release signing key (release.go),
// but auto-generated: every instance checkpoints from its first boot with no
// operator step, and the key's continuity — not its secrecy from the operator
// — is what verification leans on.
func loadOrCreateCheckpointKey(path string) (ed25519.PrivateKey, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		_, priv, gerr := ed25519.GenerateKey(rand.Reader)
		if gerr != nil {
			return nil, gerr
		}
		enc := base64.StdEncoding.EncodeToString(priv.Seed())
		if werr := os.WriteFile(path, []byte(enc+"\n"), 0o600); werr != nil {
			return nil, fmt.Errorf("write checkpoint key: %w", werr)
		}
		return priv, nil
	}
	if err != nil {
		return nil, err
	}
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(b)))
	if err != nil {
		return nil, fmt.Errorf("checkpoint key %s: %w", path, err)
	}
	if len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("checkpoint key %s: want %d-byte seed, got %d", path, ed25519.SeedSize, len(seed))
	}
	return ed25519.NewKeyFromSeed(seed), nil
}

// runCheckpointer is the ticker; tests call sweepCheckpoint directly (the
// runScheduler/sweepDueScheduled split, main.go).
func (s *Server) runCheckpointer() {
	for range time.Tick(checkpointInterval) {
		s.sweepCheckpoint()
	}
}

// sweepCheckpoint folds new journal rows into checkpoints until the backlog is
// drained, returning how many checkpoints it wrote. Zero new rows → zero work:
// an idle instance's chain simply doesn't grow (no heartbeat checkpoints —
// "nothing happened" is exactly what an unchanged head attests).
func (s *Server) sweepCheckpoint() int {
	wrote := 0
	for {
		prev, havePrev, err := s.db.latestCheckpoint()
		if err != nil {
			logCkptErr("latest", err)
			return wrote
		}
		after := int64(0)
		prevChain := ""
		if havePrev {
			after, prevChain = prev.SeqTo, prev.Chain
		}
		rows, err := s.db.journalAfter(after, checkpointBatchSize)
		if err != nil {
			logCkptErr("journal", err)
			return wrote
		}
		if len(rows) == 0 {
			return wrote
		}
		leaves := make([][32]byte, len(rows))
		for i, r := range rows {
			leaves[i] = journalLeafHash(r)
		}
		root := merkleRoot(leaves)
		p := ckptPayload{
			SeqFrom:   rows[0].Seq,
			SeqTo:     rows[len(rows)-1].Seq,
			Root:      hex.EncodeToString(root[:]),
			PrevChain: prevChain,
			TS:        time.Now().Unix(),
		}
		p.Chain = chainHash(p.PrevChain, p.Root, p.SeqTo)
		priv, err := s.checkpointKey()
		if err != nil {
			logCkptErr("key", err)
			return wrote
		}
		signed, err := signCheckpoint(priv, p)
		if err != nil {
			logCkptErr("sign", err)
			return wrote
		}
		if err := s.db.insertCheckpoint(p, signed); err != nil {
			logCkptErr("store", err)
			return wrote
		}
		wrote++
		if len(rows) < checkpointBatchSize {
			return wrote
		}
	}
}

// logCkptErr keeps sweep failures loud but rate-sane: a broken checkpointer
// must never take messaging down with it, and must never fail silently either.
func logCkptErr(stage string, err error) {
	fmt.Fprintf(os.Stderr, "checkpoint %s: %v\n", stage, err)
}

// getCheckpoints serves the chain, member-token-gated: the chain leaks
// activity volume and timing, so it is for members and monitors (who hold
// member credentials), not the public. `after` is a checkpoint row id — a
// verifier keeps its last-seen head and pages forward from it.
func (s *Server) getCheckpoints(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if !s.tokenOK(token) {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	after, _ := strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
	cps, err := s.db.checkpointsAfter(after, 100)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	priv, err := s.checkpointKey()
	if err != nil {
		httpError(w, http.StatusInternalServerError, "key error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"checkpoints": cps,
		"public_key":  base64.StdEncoding.EncodeToString(priv.Public().(ed25519.PublicKey)),
	})
}
