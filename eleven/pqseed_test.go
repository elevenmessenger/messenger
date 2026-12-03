package main

import (
	"testing"

	"lchat/internal/client"
)

// 🤖 A sign-in resync rewrites every space from the vault. A vault entry that
// predates this terminal's ML-KEM seed must not wipe the seed
// (docs/pq-key-wrap.md § Rollout step 3).
func TestSaveSpaceKeepsLocalSeed(t *testing.T) {
	st, err := openStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	local := &client.Session{Base: "https://a.11ch.at", Token: "t", UserPub: "P", UserPriv: "K", UserPqPriv: "SEED"}
	if err := st.saveSpace(local); err != nil {
		t.Fatal(err)
	}
	fromVault := &client.Session{Base: "https://a.11ch.at", Token: "t", UserPub: "P", UserPriv: "K", LabelPublished: true}
	if err := st.saveSpace(fromVault); err != nil {
		t.Fatal(err)
	}
	got, err := st.spaces()
	if err != nil || len(got) != 1 || got[0].UserPqPriv != "SEED" || !got[0].LabelPublished {
		t.Fatalf("resync dropped the seed: %+v %v", got, err)
	}
}
