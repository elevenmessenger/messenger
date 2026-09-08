package main

import (
	"bytes"
	"encoding/json"
	"lchat/internal/e2ee"
	"net/http"
	"os"
	"os/exec"
	"testing"
	"time"
)

// Separate modules keep gomobile's Go/tool dependencies out of the server. This
// opt-in integration gate runs the shared engine against our actual router.
func TestMobileCoreFullStack(t *testing.T) {
	if os.Getenv("ELEVEN_MOBILE_TEST") != "1" {
		t.Skip("run ./tools/dev test mobile-stack")
	}
	ts, _ := newTestServer(t)
	person := joinForTest(t, ts.URL, "Mobile")
	friend := joinForTest(t, ts.URL, "Friend")
	uid, _ := person.Me()
	friendUID, _ := friend.Me()
	key, _ := e2ee.GenerateKey()
	b64 := e2ee.B64uEncode(key)
	first, _ := e2ee.WrapThreadKey(b64, person.Session.UserPub)
	second, _ := e2ee.WrapThreadKey(b64, friend.Session.UserPub)
	name, _ := e2ee.EncryptJSON(key, map[string]string{"name": "Mobile test"})
	body, _ := json.Marshal(map[string]any{"token": person.Session.Token, "kind": "group", "name_blob": name, "members": []map[string]string{{"user_id": uid, "wrapped": first}, {"user_id": friendUID, "wrapped": second}}})
	resp, err := http.Post(ts.URL+"/api/threads", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatal("create failed")
	}
	secret := mintInviteForTest(t, ts.URL, "", false)
	session, _ := json.Marshal(person.Session)
	cmd := exec.Command("go", "test", "-race", "-run", "^TestFullStack$", "-count=1", "-v", ".")
	cmd.Dir = "mobile"
	cmd.Env = append(os.Environ(), "GOTOOLCHAIN=go1.26.0", "ELEVEN_TEST_SESSION="+string(session), "ELEVEN_TEST_INVITE="+ts.URL+"/join/mobile#"+secret)
	// Child tests never print synthetic identities, tokens or link fragments.
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("shared core integration failed: %v\n%s", err, out)
	}
}

// Device rig: explicit opt-in, synthetic identities only, owned by this test.
// Write the stop file to tear down. It never reads the developer's saved spaces.
func TestMobileDeviceRig(t *testing.T) {
	fixturePath := os.Getenv("ELEVEN_MOBILE_FIXTURE")
	if fixturePath == "" {
		t.Skip("run ./tools/dev test mobile-rig <fixture-path>")
	}
	ts, _ := newTestServer(t)
	person := joinForTest(t, ts.URL, "Mobile Tester")
	friend := joinForTest(t, ts.URL, "Web Tester")
	uid, _ := person.Me()
	friendUID, _ := friend.Me()
	key, _ := e2ee.GenerateKey()
	b64 := e2ee.B64uEncode(key)
	first, _ := e2ee.WrapThreadKey(b64, person.Session.UserPub)
	second, _ := e2ee.WrapThreadKey(b64, friend.Session.UserPub)
	name, _ := e2ee.EncryptJSON(key, map[string]string{"name": "Mobile test"})
	body, _ := json.Marshal(map[string]any{"token": person.Session.Token, "kind": "group", "name_blob": name, "members": []map[string]string{{"user_id": uid, "wrapped": first}, {"user_id": friendUID, "wrapped": second}}})
	resp, err := http.Post(ts.URL+"/api/threads", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	var created struct {
		ThreadID string `json:"thread_id"`
	}
	err = json.NewDecoder(resp.Body).Decode(&created)
	resp.Body.Close()
	if err != nil || created.ThreadID == "" {
		t.Fatal("create failed")
	}
	if err = friend.Send(created.ThreadID, "Hello Android and iOS from the real server"); err != nil {
		t.Fatal(err)
	}
	secret, _ := e2ee.RandomSecret()
	invite, _ := e2ee.DeriveInvite(secret)
	wrapped, _ := e2ee.EncryptJSON(invite.WrapKey, map[string]string{"priv": person.Session.UserPriv, "pub": person.Session.UserPub})
	inviteBody, _ := json.Marshal(map[string]any{"id": invite.ID, "claim_hash": invite.ClaimHash, "user_id": uid, "wrapped": wrapped})
	req, _ := http.NewRequest("POST", ts.URL+"/api/admin/key-invites", bytes.NewReader(inviteBody))
	req.Header.Set("Authorization", "Bearer admintok")
	req.Header.Set("Content-Type", "application/json")
	inviteResp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	inviteResp.Body.Close()
	if inviteResp.StatusCode != 200 {
		t.Fatal("device invite failed")
	}
	fixture, _ := json.Marshal(map[string]any{"session": person.Session, "thread": created.ThreadID, "key": b64, "dev_link": ts.URL + "/join/mobile#e1." + secret + "~Mobile%20Tester"})
	if err = os.WriteFile(fixturePath, fixture, 0600); err != nil {
		t.Fatal(err)
	}
	t.Log("synthetic mobile rig ready")
	deadline := time.After(45 * time.Minute)
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-deadline:
			t.Fatal("device rig timed out")
		case <-tick.C:
			if _, err := os.Stat(fixturePath + ".stop"); err == nil {
				return
			}
		}
	}
}
