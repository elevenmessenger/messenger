# 🤖 Model providers

Which company runs the language model behind a bot's replies is sidecar config.
The code is `internal/bot/provider.go`, tracked in #861. Nothing here changes the
trust model in `docs/bots.md`: the key and decrypted messages meet only in the
sidecar, never in the server process, but **the provider does see the messages a
bot sends it**. Eleven tells members which provider that is, because the system
prompt names it.

## Choosing a provider

Set these in the sidecar's env. On Carloku that's the `eleven-bots` app's default
settings bundle, which every bot sidecar reads, including the ones cloud creates
on an AI opt-in, so one change moves every space's bots. On a router box it's
`/data/<host>-bot.env`. With none of them set, a sidecar behaves exactly as it
did before the seam: Anthropic, with `ANTHROPIC_API_KEY`.

| Variable | Meaning |
|---|---|
| `LCHAT_AI_PROVIDER` | `anthropic` (the default), `tensorx`, or any other name for a custom endpoint |
| `ANTHROPIC_API_KEY` | Anthropic's key (a secret) |
| `TENSORX_API_KEY` | TensorX's key (a secret) |
| `LCHAT_AI_KEY` | A custom provider's key (a secret) |
| `LCHAT_AI_BASE_URL` | Overrides the provider's URL. Required for a custom provider. |
| `LCHAT_AI_AUTH` | How the key travels: `x-api-key` (the default) or `bearer` |
| `LCHAT_MODEL` | The reply model. Required for a custom provider. |
| `LCHAT_CLASSIFIER_MODEL` | The small model that decides if a group message is addressed to the bot |
| `LCHAT_CLASSIFIER_MAX_TOKENS` | That model's budget |

Each provider carries its own defaults for all of these (`aiProviders` in
`provider.go`): its URL, its auth header, a model per role (replies, and the
yes/no classifier), the classifier's token budget, and whether reply calls ask
for adaptive thinking. Anthropic does; TensorX's models think unasked, so it
doesn't.

The sidecar logs one line at start: the provider, its URL and both models, never
the key. A config it can't use logs `bot: model replies off:` with the reason.

`lchat add-bot` and controld, the router-box paths, still hand a new sidecar
`ANTHROPIC_API_KEY` only. They're being retired with the router fleet, so a
router-box sidecar moves provider by editing its env file by hand.

Three rules protect members and the keys:

- **Each key goes only to its own provider.** A built-in provider reads only its
  own variable, so both keys can sit in one bundle, and switching provider, or
  rolling back, is a change to `LCHAT_AI_PROVIDER` alone. A provider whose key is
  missing drops the bot to its deterministic floor, and the log says why.
- **A provider that can't be used never falls back to Anthropic.** That would send
  decrypted messages somewhere the operator didn't choose.
- **The base URL must be https**, except on loopback.

A model saved on one provider (the admin console's picker, a member bot's
charter) falls back to the next provider's default when that provider can't
serve it: a `claude-*` id on TensorX, or a TensorX id back on Anthropic.

**The admin picker follows the provider.** Each provider lists the models an
admin can choose (`models` in `aiProviders`; a custom provider offers its
`LCHAT_MODEL`). The sidecar reports that catalog to its space when it declares
itself "ai" (`POST /api/bot-config`), the space keeps the latest in its config
(`internal/messenger/aimodels.go`), and the console reads it from `/api/admin/settings`
(`web/static/aimodels.js`). Until a sidecar has reported one, the picker offers
only the default. A bot's saved model the catalog doesn't list stays selectable,
marked as not offered, so opening and saving the editor never changes it.

**Budgets.** cloud prices usage from `LCHAT_CLOUD_AI_RATES`, keyed by model id. A
model missing from it prices at zero, so add the provider's models there before
moving spaces, or the included-AI allowance never runs out.

## Switching the bots on Carloku

`./deploy/ops carloku ai` (`deploy/ops-carloku-ai.sh`) is the only path. Every
write is a dry run without `--apply`, and anything that reads a key refuses to
run in an agent shell: run those in your own terminal.

```sh
./deploy/ops carloku ai status                  # provider, key names, each sidecar's provider line
./deploy/ops carloku ai probe tensorx           # live test, key from Bitwarden "TensorX Key"
./deploy/ops carloku ai switch tensorx          # dry run
./deploy/ops carloku ai switch tensorx --apply  # seal TENSORX_API_KEY, then LCHAT_AI_PROVIDER=tensorx
./deploy/ops carloku ai rollback --apply        # LCHAT_AI_PROVIDER=anthropic; no key touched
```

The key is sealed before the provider flips, so a sidecar that restarts in
between keeps working on the old provider. The Anthropic key stays sealed
through a switch, which is what makes rollback a one-value change.

## Adding a provider

**If it has a Messages-compatible API** (`POST /v1/messages`), try it with env vars
alone, then add an entry to `aiProviders` once it's worth naming. Test the classifier
first. A model that thinks by default can spend its whole budget before it answers,
and the bot then stays quiet in groups, logging `addressed-classifier: no answer`.

**If it has a different API** (OpenAI's, say), implement `modelClient`, translating
to and from the `anthRequest` and `anthResponse` shapes, and return it from
`newModelClient`.

Unit tests run every built-in provider through an `httptest` fake
(`provider_test.go`). `TestLiveProvider` (`provider_live_test.go`) calls the real
one and is skipped unless `LCHAT_LIVE_AI_TEST=1`: a reply, two tool loops, a
stream, the classifier, and the replay check below. It logs shapes, usage and
timings, never model text or the key.

The Node reference sidecar in `agent/` still speaks to Anthropic only.

## TensorX

Measured against `/v1/messages` on 2026-11-05 with small samples, and through
scripted probes rather than a real conversation.

**Works:** `x-api-key` auth, tools and no-argument tools, tool loops with thinking
blocks echoed back (they arrive unsigned), and streaming.

**Differs from Anthropic:**

- **Thinking is on by default** for most models, and `thinking: {"type":"disabled"}`
  did not turn it off on `glm-5.3-flash`, `minimax-m3.1-flash` or `qwen3.8-27b`.
  Thinking is billed as output, and TensorX documents `glm-5.3` returning no text
  at `max_tokens: 400`, so budgets need more room than on Claude.
- **Cache usage isn't reliably reported.** `cache_read_input_tokens` appeared on
  `glm-5.3` only, so the usage meter can count cached input as fresh.
- **Rate limits are per key**: 60 requests a minute by default. A higher tier needs
  consumed spend (from $250) and a request to TensorX support, and depositing credit
  doesn't count. `max_tokens` is reserved against the tokens-per-minute limit while
  a request runs. Every sidecar of `eleven-bots` reads the same key, so that limit
  is shared by every space at once, and one reply can be several calls (the
  classifier, tool rounds). A 429 is retried twice, a second or two apart, and then the call fails.

**Unresolved:** an exact repeat of a request came back with an identical reply in
about 200ms, on a prompt that should vary. A new question on the same prompt prefix
took the normal time. That looks like a stored response being replayed, which would
sit awkwardly with TensorX's privacy policy ("Held in volatile memory only for the
lifetime of the request") and also means a member repeating a question could get the
same words back. Its docs describe only prefix caching in GPU memory. Get TensorX's
answer before moving real spaces. The live test's `replay` step measures it: two
identical requests, and whether the replies and usage come back byte-identical.
