# 🤖 Eleven's admin site

`lchat admin run` serves the site Eleven's own operators use to see how the
business is doing: every team, how many people use Eleven, what comes in and
what it costs. It's for the people who run Eleven. A space's own admin uses the
Admin app inside their space, and self-hosters don't need this at all.

Code: `internal/admin`. Planned address: `admin.elevenmessenger.com`.

`./deploy/ops admin setup` lists every step of putting it there: the DNS
record, the Carloku app and the secrets. It changes nothing until you add
`--apply` in your own terminal, because it opens Bitwarden. Run it again to
change who's on the list or, with `--rotate`, to replace the keys.

## Why it isn't a page on home

Home holds everyone's sign-ins. A page that lists every team would put a
second, very different job in the same process, with the same database and the
same session cookies. As its own service, a mistake in the admin can't reach a
sign-in, and a break-in at the admin finds only what the admin can see.

## What it can see, and what it can't

For its figures it gets one thing: cloud's `GET /api/report` (`internal/cloudreport` has the
exact shape).

| It sees | It never sees |
|---|---|
| A space's address, and its name unless the name is sealed | Messages, files, group names, photos |
| Plan, number of people, storage, last check-in | Who the people are, or who owns the space |
| Income and running costs | Card or bank details |
| One row of totals per day | When or how much anyone talks |

The report has its own token, `LCHAT_CLOUD_REPORT_TOKEN` on cloud. It opens
that one route. Cloud's admin token could create and delete spaces, so the
admin site must never be given it.

"Last check-in" is not activity. A space that's awake reports every day whether
or not anyone is there.

## Inviting someone

An operator fills in a first name, an email address and a note, and home sends
a designed email with a link that lets that one person start one space. Or they
get the link to pass on themselves.

Home does the sensitive part (`home/invitesend.go`). It holds the key that
signs invites and the mail account, and it keeps the daily limit. The admin
holds a key that can only ask. If the admin were broken into, the most it could
do is use up that day's invitations, and home's log would show it.

Every invitation is written down before it's asked for: the person's first
name, who sent it, when, and what became of it. The email address passes
through to home and isn't stored in either place. The link is shown once and
isn't stored either.

"Started a space" comes from home, which knows that an invitation was used. It
doesn't say by whom.

## Signing in

There are no passwords or emailed codes, so there's nothing to guess or phish.
An operator's device holds a passkey for this site, and signing in is Face ID,
Touch ID or the screen lock. A session lasts 12 hours.

**Who is allowed in** is the setting `LCHAT_ADMIN_OPERATORS`:

```
Sam Byrne <sam@example.com>, Jo Park <jo@example.com>
```

It's checked on every request. Run `ops admin setup --operators "…" --apply` with
the new list, and whoever is no longer on it is out.

**Setting up a device** takes an operator link:

```sh
./deploy/ops admin link sam@example.com
```

The link works once, for 24 hours, for someone already on the list. Run it
again for a second device. For a lost device add `--replace`, which shuts out
every device that person had before.

Links are signed on an operator's own machine with a private key that never
goes near the server. The server holds the public half and can only check a
link. So nothing on the server, its settings included, can let a new person in.
The private key is in Bitwarden, in a note of its own. `ops admin link` reads
it there and runs `lchat admin operator-link`.

There is no limit on sign-in attempts. A passkey can't be guessed, and a limit
that everyone shares would let a stranger lock the operators out.

## Settings

| Name | What it is |
|---|---|
| `LCHAT_ADMIN_ORIGIN` | The site's own address, `https://…`. Passkeys are tied to it |
| `LCHAT_ADMIN_OPERATORS` | Who's allowed in |
| `LCHAT_ADMIN_LINK_PUBLIC_KEY` | Checks operator links. Not a secret |
| `LCHAT_ADMIN_CLOUD_URL` | Cloud's address |
| `LCHAT_ADMIN_CLOUD_TOKEN` | **Secret.** The same value as cloud's `LCHAT_CLOUD_REPORT_TOKEN` |
| `LCHAT_ADMIN_HOME_URL` | Home's address. Leave this and the next one out for an admin with no invitations |
| `LCHAT_ADMIN_INVITE_KEY` | **Secret.** The key whose SHA-256 is home's `LCHAT_HOME_INVITE_SEND_KEY_SHA256` |

On Carloku, `LCHAT_SERVICE=admin` picks this service from the `lchat` binary.
`GET /healthz` answers without a token or the database.

Its database (`-db`) holds the operators' passkeys, their sessions, and used
one-time links, and the last report, so pages still open (and say how old they
are) when cloud can't be reached. If it's lost, make everyone a new link.

## What the numbers mean

- **Team:** a space someone finished setting up, or one that's paid for. Demos
  and abandoned spaces are counted at the foot of the Teams page only.
- **People:** members who aren't bots. Someone in two teams counts twice.
- **Monthly income:** each paying team's yearly amount after payment fees and
  VAT, divided by twelve.
- **Running costs:** an estimate. Hosting comes from the cost model in
  `docs/free-pool.md`. AI is what has been used so far this month.
- **Trends** start on the day cloud first kept daily totals. They can't be
  filled in for earlier days.

## How the pages are built

The server renders them with Go's `html/template`. The sidebar, and the tree of
pages on a phone, are Fiesta's (`web/static/fiesta`: release 2.3.0, unedited,
MPL-2.0, licence beside it). Eleven's colours are in `web/static/admin.css`. To
update Fiesta, replace those files with a newer release's.
