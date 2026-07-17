# 🤖 Jelly API client libraries

Small API-consumer libraries — Go, JavaScript (Node), Python, Ruby — for the
Jelly JSON API. Each is one file: an ECIES **crypto core** that opens/seals
the server's blobs, plus a **thin HTTP wrapper** (`boot` / `conversations` /
`conversation`). They exist because the API serves *ciphertext*: the server
stores every content field sealed to the team's public key and cannot decrypt
what it stores, so an API consumer has to do exactly what the web client
does — hold the team private key and open blobs locally.

Nothing here is published to a package registry (no build steps, no lockfiles
— matching the rest of this repo). Vendor the one file for your language.

## The credentials model

An API credential is **two secrets that travel together**:

- a **bearer token** — authenticates every request
  (`Authorization: Bearer …`); the server stores only its hash;
- the **team private key** — PKCS#8 DER, base64url-encoded — decrypts
  content.

The server can mint tokens but can never produce the key: it holds only the
public half. Credentials are therefore handed over **out-of-band by a team
admin's browser**, the same way member sign-in works — the link `#fragment`
carries token + key and never reaches the server. Treat the pair as one
credential: the token alone yields structural metadata and ciphertext; the
key alone yields nothing. None of these libraries ever sends the key
anywhere — it is used only for local decryption and for sealing outbound
comments/drafts.

## Wire format

`sealed = base64url-without-padding( ephPub || iv || ct )`

| part   | bytes | meaning                                                    |
|--------|------:|------------------------------------------------------------|
| ephPub |    65 | ephemeral P-256 public key, uncompressed point (`0x04 …`)   |
| iv     |    12 | AES-GCM nonce                                               |
| ct     |   ≥16 | AES-256-GCM ciphertext with the 16-byte tag **appended**    |

Key derivation: `ECDH(ephemeral, team key)` → shared secret is the shared
point's **X coordinate** (what Go `crypto/ecdh`'s `ECDH()` and WebCrypto's
`deriveBits` return) → `HKDF-SHA256(secret, salt=empty, info="jelly-seal",
32 bytes)` → AES-256-GCM key. No additional authenticated data.

Private keys travel as base64url PKCS#8 DER; public keys as base64url of the
raw 65-byte point. Sealed payloads are JSON: `{"subject":…}` for subjects,
`{"text":…}` for previews and internal notes, `{"name":…}` for contact
names, and `{subject?, text?, html?, from?, to?, attachments?}` for message
payloads. The format is pinned across implementations by
`../test/interop/seal-vector.json`, which was sealed by the server's
`crypto.go`; every suite here must open it.

## What the wrappers return

`conversations(view)` and `conversation(id)` return the API's JSON with
sealed fields decrypted into plain siblings. Blobs that fail to open become
`null`/`None`/`nil` — never an error — so a consumer with a stale key sees
structure, not garbage (same behaviour as the web client):

- listing rows gain `subject`, `preview`, and `contact.name`;
- detail responses gain `conversation.subject`, a `body` on each message and
  internal note (the parsed payload object), and a `name` on each contact.

`boot()` is a passthrough — nothing in it needs the private key — and its
`team.pub` is the public key to `seal`/`seal_json` against when POSTing
sealed comments (`POST /api/conversations/{id}/comments {"sealed": …}`) or
drafts.

## Quickstarts

### Go (`clients/go`, module `jellyclient`, zero dependencies)

```go
// go.mod: require jellyclient v0.0.0  +  replace jellyclient => ./clients/go
c := jellyclient.New("https://acme.letsjelly.com", token, teamPrivateKey)
convs, err := c.Conversations("inbox")
fmt.Println(convs[0]["subject"])

sealed, err := jellyclient.SealJSON(teamPub, map[string]string{"text": "internal note"})
```

### JavaScript (`clients/js/jelly.mjs`, Node 18+, zero dependencies)

```js
import { JellyClient, sealJSON } from "./jelly.mjs";
const c = new JellyClient("https://acme.letsjelly.com", token, teamPrivateKey);
const convs = await c.conversations();
console.log(convs[0].subject);
```

### Python (`clients/python/jelly_client.py`, needs `cryptography`)

```python
from jelly_client import JellyClient, seal_json
c = JellyClient("https://acme.letsjelly.com", token, team_private_key)
print(c.conversations()[0]["subject"])
```

### Ruby (`clients/ruby/jelly_client.rb`, stdlib only)

```ruby
require_relative "jelly_client"
c = Jelly::Client.new("https://acme.letsjelly.com", token, team_private_key)
puts c.conversations.first["subject"]
```

## Running the tests

```sh
bash clients/test.sh                          # everything below + cross-language checks
cd clients/go && go test ./...                # Go
node --test clients/js/jelly.test.mjs         # Node
python3 clients/python/test_jelly_client.py   # Python
ruby clients/ruby/test_jelly_client.rb        # Ruby
```

Interop coverage: the committed vector was sealed by the Go server code and
all four suites open it (**Go → each**); each suite round-trips its own seal
(**each → itself**); `test.sh` then has Python, Ruby and Node each seal a
fresh blob to the vector's public key and every *other* language — including
the Go reference — open it (**each → every other**). No suite needs a live
server: Go and Node drive their wrappers against a local HTTP stub, Python
and Ruby drive the enrichment functions directly.
