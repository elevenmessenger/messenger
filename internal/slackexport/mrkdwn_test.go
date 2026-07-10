package slackexport

import "testing"

func TestTranslateMrkdwn(t *testing.T) {
	users := map[string]string{"U1": "Alice"}
	channels := map[string]string{"C1": "general"}
	for _, tc := range []struct{ in, want string }{
		{"plain text", "plain text"},
		{"<@U1> hi", "@Alice hi"},
		{"<@U9> hi", "@U9 hi"},                       // unknown id degrades readably
		{"<@U9|carol> hi", "@carol hi"},              // alias wins
		{"<#C1> and <#C1|general-alias>", "#general and #general-alias"},
		{"<#C9>", "#C9"},
		{"<https://a.io>", "https://a.io"},
		{"<https://a.io|the site>", "the site (https://a.io)"},
		{"<https://a.io|https://a.io>", "https://a.io"}, // label == url: no doubling
		{"<!here> <!channel> <!everyone>", "@here @channel @everyone"},
		{"<!date^1700000000^{date_short}|Nov 14>", "Nov 14"},
		{"<!subteam^S1|@devs>", "@devs"},
		{"a &lt;b&gt; &amp; c", "a <b> & c"},
		// Entities unescape AFTER tag parsing: text talking about tags never
		// becomes one.
		{"&lt;@U1&gt;", "<@U1>"},
		{"mixed <@U1> says &lt;hi&gt;", "mixed @Alice says <hi>"},
	} {
		if got := TranslateMrkdwn(tc.in, users, channels); got != tc.want {
			t.Errorf("TranslateMrkdwn(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}
