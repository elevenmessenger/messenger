# 🤖 Incident notes: the optional hand-written half of a problem

The status app (`./status`) works out every problem from its own checks: when
a service starts answering slowly or stops answering, when it gets worse and
when it passes again. That record is always on the page. These files add the
part a check cannot know, in a person's words: what is affected, what is not,
and what is being done ("Messages are not affected").

One JSON file per problem, changelog-style, so parallel PRs never conflict.
File name `YYYY-MM-DD-<service>-<slug>.json`:

```json
{
  "service": "fetch",
  "started": "2026-11-28T14:05:00Z",
  "summary": "Previews take up to 8 seconds. Messages and photos are not affected.",
  "updates": [
    { "at": "2026-11-28T14:15:00Z", "text": "We have seen previews slow down and are looking into it." },
    { "at": "2026-11-28T14:28:00Z", "text": "One busy website is answering slowly. We are adding a shorter wait." }
  ]
}
```

- `service` is the slug from the status app's service table
  (`status/services.go`): `spaces`, `signin`, `push`, `fetch`, `cloud`,
  `connect`, `links`, `tunnel`.
- `started` is approximate. The app attaches the note to the problem on that
  service that started nearest to it, within two hours either side.
- `summary` is shown under the check-derived description; `updates` join the
  check-derived timeline. Both are optional.
- A note reaches the page on the next deploy of `eleven-status`
  (`./deploy/ops carloku status deploy`).

The same bar as the access ledger's why-entries applies: what, not how; never
a credential, an email, a space's name or a member's name.
