package main

// eleven import slack — migrate a Slack workspace export into a fresh Eleven
// space. See docs/slack-import.md for the design and trust model.

import (
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"lchat/internal/slackapi"
	"lchat/internal/slackexport"
	"lchat/internal/slackimport"
)

const importUsage = `usage: eleven import slack [export.zip] --url <space> --admin-token <token>

With an export.zip, that archive is the source. Without one, --slack-token is
required and the whole workspace is fetched from Slack's API into --snapshot
(public channels only; resumable), then imported from there.`

func runImport(args []string) {
	if len(args) < 1 || args[0] != "slack" {
		die(importUsage)
	}
	fs := flag.NewFlagSet("import slack", flag.ExitOnError)
	baseURL := fs.String("url", "", "the space to import into (https://…)")
	adminToken := fs.String("admin-token", os.Getenv("ELEVEN_ADMIN_TOKEN"), "the space's admin token (env: ELEVEN_ADMIN_TOKEN)")
	slackToken := fs.String("slack-token", os.Getenv("SLACK_TOKEN"), "Slack token: fetches the workspace in API mode, downloads file bytes in both modes (env: SLACK_TOKEN)")
	snapshotDir := fs.String("snapshot", "slack-snapshot", "API mode: directory the workspace is mirrored into (resumable)")
	expireDays := fs.Int("expire-days", 14, "days before unclaimed sign-in links die")
	journalPath := fs.String("journal", "", "resume-state file (default: <source>.eleven-import.db)")
	dryRun := fs.Bool("dry-run", false, "fetch/parse and print the plan; import nothing")
	force := fs.Bool("force", false, "skip the fresh-space check")
	manifest := fs.Bool("manifest", false, "print the Eleven Importer Slack-app manifest + setup steps, then exit")
	// Go's flag package stops at the first positional arg — parse, take the
	// optional export path, then parse the remainder so flags work on either side.
	_ = fs.Parse(args[1:])
	rest := fs.Args()
	exportPath := ""
	if len(rest) > 0 {
		exportPath = rest[0]
		_ = fs.Parse(rest[1:])
		if len(fs.Args()) != 0 {
			die(importUsage)
		}
	}

	if *manifest {
		printManifest()
		return
	}

	var ex *slackexport.Export
	var err error
	source := exportPath
	if exportPath != "" {
		fmt.Fprintf(os.Stderr, "reading %s…\n", exportPath)
		ex, err = slackexport.ReadZip(exportPath)
	} else {
		if *slackToken == "" {
			die(importUsage)
		}
		sc := &slackapi.Client{Token: *slackToken, Logf: func(format string, a ...any) {
			fmt.Fprintf(os.Stderr, format+"\n", a...)
		}}
		if _, err := sc.Fetch(*snapshotDir); err != nil {
			die("%v\n\nThe fetch is resumable: run the same command again (snapshot: %s)", err, *snapshotDir)
		}
		source = *snapshotDir
		ex, err = slackexport.Parse(os.DirFS(*snapshotDir))
	}
	if err != nil {
		die("%v", err)
	}
	printPlan(ex, *slackToken != "")
	if *dryRun {
		return
	}
	if *baseURL == "" || *adminToken == "" {
		die("--url and --admin-token are required (get the token from your admin link)")
	}

	jp := *journalPath
	if jp == "" {
		jp = strings.TrimRight(source, "/") + ".eleven-import.db"
	}
	journal, err := slackimport.OpenJournal(jp, *adminToken)
	if err != nil {
		die("%v", err)
	}
	defer journal.Close()

	var fetch func(slackexport.File) ([]byte, error)
	if *slackToken != "" {
		fetch = slackFetcher(*slackToken)
	}
	rep, err := slackimport.Run(slackimport.Options{
		Base:        *baseURL,
		AdminToken:  *adminToken,
		Export:      ex,
		Journal:     journal,
		FetchFile:   fetch,
		ClaimExpiry: time.Duration(*expireDays) * 24 * time.Hour,
		Force:       *force,
		Logf: func(format string, a ...any) {
			fmt.Fprintf(os.Stderr, format+"\n", a...)
		},
	})
	if err != nil {
		die("%v\n\nThe import can be resumed: run the same command again (state: %s)", err, jp)
	}
	printReport(rep, *expireDays)
}

func printPlan(ex *slackexport.Export, withFiles bool) {
	users, bots, deleted := 0, 0, 0
	for _, u := range ex.Users {
		switch {
		case u.IsBot:
			bots++
		case u.Deleted:
			deleted++
		default:
			users++
		}
	}
	msgs, files := 0, 0
	for _, ch := range ex.Channels {
		msgs += len(ch.Messages)
		for _, m := range ch.Messages {
			files += len(m.Files)
		}
	}
	fmt.Printf("export: %d people (+%d deactivated, %d apps), %d channels, %d messages, %d files\n",
		users, deleted, bots, len(ex.Channels), msgs, files)
	for _, ch := range ex.Channels {
		fmt.Printf("  #%-24s %6d messages\n", ch.Name, len(ch.Messages))
	}
	if files > 0 && !withFiles {
		fmt.Println("note: no --slack-token, so file bytes will NOT be imported (placeholders instead)")
	}
	if len(ex.Stats.PrivateSources) > 0 {
		fmt.Printf("note: %v present but never imported — Eleven doesn't let an importer read private conversations\n",
			ex.Stats.PrivateSources)
	}
}

func printReport(rep *slackimport.Report, expireDays int) {
	fmt.Printf("\nimported: %d members, %d chats, %d messages, %d reactions, %d files (%d skipped)\n",
		rep.Ghosts, rep.Threads, rep.Messages, rep.Reactions, rep.FilesUploaded, rep.FilesSkipped)
	if len(rep.Stats.UnmappedEmoji) > 0 {
		fmt.Printf("reactions with custom emoji were skipped: %v\n", rep.Stats.UnmappedEmoji)
	}
	if len(rep.Unclaimable) > 0 {
		fmt.Printf("members with no sign-in link (deactivated/apps): %v\n", rep.Unclaimable)
	}
	fmt.Printf(`
Sign-in links — send each person THEIR link, individually (a link IS that
person's account: never post the list anywhere shared). Links die in %d days;
whoever misses the window can join fresh with a normal invite.

`, expireDays)
	for _, cl := range rep.ClaimLinks {
		fmt.Printf("%-30s %s\n", cl.Name, cl.Link)
	}
}

func printManifest() {
	fmt.Printf(`To connect the importer to your Slack, create the "Eleven Importer" app
from this manifest — it takes about a minute and asks for exactly the four
read scopes the import needs (no bot, no events, nothing it can post with):

 1. Open https://api.slack.com/apps → Create New App → "From a manifest"
 2. Pick your workspace, paste the JSON below, and create the app
 3. OAuth & Permissions → Install to Workspace → allow
 4. Copy the "User OAuth Token" (xoxp-…), then:

    eleven import slack --slack-token xoxp-… --url <space> --admin-token <token>

%s
`, slackapi.AppManifest)
}

// slackFetcher downloads url_private file bytes with the Slack token,
// honouring 429 Retry-After (Slack throttles file downloads hard).
func slackFetcher(token string) func(slackexport.File) ([]byte, error) {
	hc := &http.Client{Timeout: 5 * time.Minute}
	const maxBytes = 50 << 20 // the server's per-upload cap
	return func(f slackexport.File) ([]byte, error) {
		if f.Size > maxBytes {
			return nil, fmt.Errorf("%s is %d bytes (over the 50 MB cap)", f.Name, f.Size)
		}
		for attempt := 0; ; attempt++ {
			req, err := http.NewRequest("GET", f.URLPrivate, nil)
			if err != nil {
				return nil, err
			}
			req.Header.Set("Authorization", "Bearer "+token)
			resp, err := hc.Do(req)
			if err != nil {
				return nil, err
			}
			if resp.StatusCode == http.StatusTooManyRequests && attempt < 5 {
				wait := 10 * time.Second
				if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && s > 0 {
					wait = time.Duration(s) * time.Second
				}
				resp.Body.Close()
				time.Sleep(wait)
				continue
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				return nil, fmt.Errorf("%s: HTTP %d", f.Name, resp.StatusCode)
			}
			data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
			if err != nil {
				return nil, err
			}
			if len(data) > maxBytes {
				return nil, fmt.Errorf("%s exceeds the 50 MB cap", f.Name)
			}
			return data, nil
		}
	}
}
