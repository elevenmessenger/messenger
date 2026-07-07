package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

// fakeCloud stands in for the cloud provisioner and captures what home sends.
func fakeCloud(t *testing.T, status int, body map[string]any) (*httptest.Server, *http.Request, *[]byte) {
	t.Helper()
	var captured http.Request
	var capturedBody []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		captured = *r
		buf := new(bytes.Buffer)
		buf.ReadFrom(r.Body)
		capturedBody = buf.Bytes()
		writeJSON(w, status, body)
	}))
	t.Cleanup(srv.Close)
	return srv, &captured, &capturedBody
}

func postSpaces(t *testing.T, ts *httptest.Server, token string) *http.Response {
	t.Helper()
	req, _ := http.NewRequest("POST", ts.URL+"/api/spaces", nil)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}

func TestFeaturesReflectsProvisioner(t *testing.T) {
	ts, s := newTestServer(t)

	// Unconfigured: spaces off (and the endpoint needs no auth).
	resp, err := http.Get(ts.URL + "/api/features")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var f map[string]any
	json.NewDecoder(resp.Body).Decode(&f)
	if f["spaces"] != false {
		t.Errorf("unconfigured: spaces = %v, want false", f["spaces"])
	}

	// Configured: spaces on.
	s.cloud = newCloudProvisioner("https://cloud.example.com", "tok")
	resp2, err := http.Get(ts.URL + "/api/features")
	if err != nil {
		t.Fatal(err)
	}
	defer resp2.Body.Close()
	var f2 map[string]any
	json.NewDecoder(resp2.Body).Decode(&f2)
	if f2["spaces"] != true {
		t.Errorf("configured: spaces = %v, want true", f2["spaces"])
	}
}

func TestCreateSpaceRequiresAuth(t *testing.T) {
	ts, _ := newTestServer(t)
	if resp := postSpaces(t, ts, ""); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("no token: status = %d, want 401", resp.StatusCode)
	}
}

func TestCreateSpaceUnconfigured(t *testing.T) {
	ts, s := newTestServer(t)
	_, token := seedUser(t, s)

	resp := postSpaces(t, ts, token)
	if resp.StatusCode != http.StatusNotImplemented {
		t.Fatalf("status = %d, want 501", resp.StatusCode)
	}
	var m map[string]any
	json.NewDecoder(resp.Body).Decode(&m)
	if m["error"] != "unavailable" {
		t.Errorf("error = %v, want unavailable", m["error"])
	}
}

func TestCreateSpaceRelaysSuccess(t *testing.T) {
	ts, s := newTestServer(t)
	uid, token := seedUser(t, s)

	cloud, captured, capturedBody := fakeCloud(t, http.StatusCreated, map[string]any{
		"host": "amber-fox-42.example.com", "url": "https://amber-fox-42.example.com",
		"setup_link": "https://amber-fox-42.example.com/join/setup#S",
	})
	s.cloud = newCloudProvisioner(cloud.URL, "caller-token")

	resp := postSpaces(t, ts, token)
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d, want 201", resp.StatusCode)
	}
	var m map[string]any
	json.NewDecoder(resp.Body).Decode(&m)
	if m["host"] != "amber-fox-42.example.com" || m["setup_link"] != "https://amber-fox-42.example.com/join/setup#S" {
		t.Errorf("relayed body = %v", m)
	}

	// Home authenticated with its caller token and forwarded the user id (and
	// nothing else) as the requester.
	if got := captured.Header.Get("Authorization"); got != "Bearer caller-token" {
		t.Errorf("cloud saw Authorization %q", got)
	}
	var sent map[string]string
	json.Unmarshal(*capturedBody, &sent)
	if sent["requester"] != uid || len(sent) != 1 {
		t.Errorf("cloud saw body %v, want just requester=%s", sent, uid)
	}
}

func TestCreateSpaceRelaysQuotaAndCapacity(t *testing.T) {
	ts, s := newTestServer(t)
	_, token := seedUser(t, s)

	quota, _, _ := fakeCloud(t, http.StatusConflict, map[string]any{
		"error": "quota_exceeded", "message": "this account already has 3 spaces (the limit)",
	})
	s.cloud = newCloudProvisioner(quota.URL, "caller-token")
	resp := postSpaces(t, ts, token)
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("quota: status = %d, want 409", resp.StatusCode)
	}
	var m map[string]any
	json.NewDecoder(resp.Body).Decode(&m)
	if m["error"] != "quota_exceeded" {
		t.Errorf("quota: error = %v", m["error"])
	}

	full, _, _ := fakeCloud(t, http.StatusServiceUnavailable, map[string]any{
		"error": "at_capacity", "message": "We can't create a new Eleven space right now — please try again later.",
	})
	s.cloud = newCloudProvisioner(full.URL, "caller-token")
	resp = postSpaces(t, ts, token)
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("capacity: status = %d, want 503", resp.StatusCode)
	}
	var m2 map[string]any
	json.NewDecoder(resp.Body).Decode(&m2)
	if m2["error"] != "at_capacity" || m2["message"] == "" {
		t.Errorf("capacity: body = %v", m2)
	}
}

func TestCreateSpaceFlattensUnexpectedStatus(t *testing.T) {
	ts, s := newTestServer(t)
	_, token := seedUser(t, s)

	weird, _, _ := fakeCloud(t, http.StatusTeapot, map[string]any{"error": "internal-detail"})
	s.cloud = newCloudProvisioner(weird.URL, "caller-token")

	resp := postSpaces(t, ts, token)
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", resp.StatusCode)
	}
	var m map[string]any
	json.NewDecoder(resp.Body).Decode(&m)
	if m["error"] != "create_failed" {
		t.Errorf("error = %v, want create_failed", m["error"])
	}
}
