package dnsname

import "testing"

func TestValid(t *testing.T) {
	ok := []string{"chat.example.com", "rtr-test.example.com", "a.b", "x1.y2.example.com"}
	bad := []string{"", "nodots", "-bad.example.com", "bad-.example.com", "has space.com", "Chat.Example.com", "a/b.com", "a..b"}
	for _, h := range ok {
		if !Valid(h) {
			t.Errorf("Valid(%q) = false, want true", h)
		}
	}
	for _, h := range bad {
		if Valid(h) {
			t.Errorf("Valid(%q) = true, want false", h)
		}
	}
}

func TestSplitList(t *testing.T) {
	if got := SplitList(" 11ch.at , Spaces.Example.COM ,"); len(got) != 2 || got[0] != "11ch.at" || got[1] != "spaces.example.com" {
		t.Fatalf("SplitList = %v", got)
	}
	if got := SplitList(""); got != nil {
		t.Fatalf("empty input = %v", got)
	}
}
