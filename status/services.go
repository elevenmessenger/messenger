package main

// 🤖 The services the status page checks, in the order it lists them.
//
// Names are plain ("Notifications", "Link previews"), Paul's call of
// 2026-11-28; the system name appears only on the service's own page. Each
// probe is an outside request to the same public name members' apps use,
// from this app on Carloku's shared fleet, which is not where any of these
// services run. The "sees / never sees" lines are the plain-language form of
// each service's trust note (CLAUDE.md, docs/*.md); keep them to what is true
// of the code, never what we hope.

type service struct {
	Slug   string
	Name   string
	Plural bool // "Notifications are" vs "Sign-in is"
	Blurb  string
	System string // the app or package behind it
	URL    string // what a check fetches
	Kind   string // healthz: body "ok <build>"; version: JSON {"build": ...}
	Sees   []string
	Never  []string
}

// slowMs is the line between a pass and "slower than usual". The page says
// "A check passes if the service answers within 2 seconds"; keep them equal.
const slowMs = 2000

// probeTimeout is when a check stops waiting and records the service down.
const probeTimeoutMs = 10000

var defaultServices = []service{
	{
		Slug: "spaces", Name: "Spaces", Plural: true,
		Blurb: "Chats and messages in every space", System: "eleven (one space, checked as a sample)",
		URL: "https://team.11ch.at/api/version", Kind: "version",
		Sees: []string{
			"Encrypted messages, photos and files, which it stores and passes on but cannot open.",
			"Which members are in which chats, and when they post.",
		},
		Never: []string{
			"The words, photos or files inside a message.",
			"Members' screen names.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "signin", Name: "Sign-in",
		Blurb: "Signing in and finding your spaces", System: "eleven-home",
		URL: "https://home.elevenmessenger.com/healthz", Kind: "healthz",
		Sees: []string{
			"The account you sign in with.",
			"An encrypted backup of your keys and saved spaces, which it cannot open.",
		},
		Never: []string{
			"Anything said in any space.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "push", Name: "Notifications", Plural: true,
		Blurb: "Alerts on iPhone and Mac", System: "eleven-push",
		URL: "https://push.elevenmessenger.com/healthz", Kind: "healthz",
		Sees: []string{
			"Which space a notification comes from, and the device it goes to.",
			"The notification itself, still encrypted.",
		},
		Never: []string{
			"The words of the notification or the message.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "fetch", Name: "Link previews", Plural: true,
		Blurb: "Previews of posted links, and GIF search", System: "eleven-fetch",
		URL: "https://fetch.11ch.at/healthz", Kind: "healthz",
		Sees: []string{
			"The web address of a link someone posts, so it can fetch the preview.",
			"The words typed into GIF search.",
		},
		Never: []string{
			"The message the link was posted in.",
			"Who posted it, or in which space.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "cloud", Name: "New spaces", Plural: true,
		Blurb: "Creating a new space", System: "eleven-cloud",
		URL: "https://cloud.elevenmessenger.com/healthz", Kind: "healthz",
		Sees: []string{
			"The account that asks for a new space, and the plan it is on.",
		},
		Never: []string{
			"Anything said in any space.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "connect", Name: "Account links", Plural: true,
		Blurb: "Connecting outside accounts to bots", System: "eleven-connect",
		URL: "https://connect.elevenmessenger.com/healthz", Kind: "healthz",
		Sees: []string{
			"The outside account a bot is being connected to, while it is connected.",
		},
		Never: []string{
			"Anything said in any space.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "links", Name: "Message links", Plural: true,
		Blurb: "Short links that open a message", System: "eleven-links",
		URL: "https://11ch.at/healthz", Kind: "healthz",
		Sees: []string{
			"The address of the space a short link points to.",
		},
		Never: []string{
			"The message the link opens.",
			"Any key that could open a message.",
		},
	},
	{
		Slug: "tunnel", Name: "Try Eleven",
		Blurb: "Running Eleven from your own computer", System: "lchat tunnel",
		URL: "https://tunnel.11ch.at/healthz", Kind: "healthz",
		Sees: []string{
			"The web requests passing to a space someone runs on their own computer.",
		},
		Never: []string{
			"The words inside a message, which stay encrypted end to end.",
			"Any key that could open a message.",
		},
	},
}

func serviceBySlug(list []service, slug string) (service, bool) {
	for _, s := range list {
		if s.Slug == slug {
			return s, true
		}
	}
	return service{}, false
}

// Verb picks "is"/"are" (or "was"/"were") for a service's name.
func (s service) Verb(present bool) string {
	switch {
	case present && s.Plural:
		return "are"
	case present:
		return "is"
	case s.Plural:
		return "were"
	}
	return "was"
}
