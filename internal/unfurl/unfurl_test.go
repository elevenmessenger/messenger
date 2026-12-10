package unfurl

import (
	"net"
	"testing"
)

func TestIsPublicIP(t *testing.T) {
	blocked := []string{"127.0.0.1", "10.0.0.5", "192.168.1.1", "172.16.0.1", "169.254.1.1", "::1", "0.0.0.0", "100.64.0.1"}
	for _, s := range blocked {
		if isPublicIP(net.ParseIP(s)) {
			t.Errorf("%s should be blocked", s)
		}
	}
	public := []string{"8.8.8.8", "1.1.1.1", "93.184.216.34", "2606:2800:220:1:248:1893:25c8:1946"}
	for _, s := range public {
		if !isPublicIP(net.ParseIP(s)) {
			t.Errorf("%s should be allowed", s)
		}
	}
}

func TestParseOG(t *testing.T) {
	page := `<html><head>
	  <title>Fallback Title</title>
	  <meta property="og:title" content="Real &amp; Title" />
	  <meta name="description" content="A nice description">
	  <meta property="og:image" content="/img/cover.png">
	</head><body>hi</body></html>`
	pv := parse(page, "https://example.com/post")
	if pv.Title != "Real & Title" {
		t.Fatalf("title = %q", pv.Title)
	}
	if pv.Description != "A nice description" {
		t.Fatalf("description = %q", pv.Description)
	}
	if pv.Image != "https://example.com/img/cover.png" {
		t.Fatalf("image = %q (relative not resolved)", pv.Image)
	}
	if !pv.OK {
		t.Fatal("should be OK")
	}
}

func TestParseOGTitleFallback(t *testing.T) {
	pv := parse(`<head><title>Just A Title</title></head>`, "https://x.com")
	if pv.Title != "Just A Title" || !pv.OK {
		t.Fatalf("fallback title = %q ok=%v", pv.Title, pv.OK)
	}
}
