# lchat — iOS & macOS client

A native SwiftUI client for [lchat](../README.md), running on **iPhone/iPad** and
on **macOS via Mac Catalyst** (same target, same code). Same end-to-end
encryption contract as the web app: the AES-GCM group key lives only in the
invite link's `#fragment`, stays on-device (Keychain), and the server only ever
sees opaque ciphertext and blob ids.

> **Two Mac stories in this project.** The original client (the **`LChat`**
> target) is an iPhone/iPad app that also runs on the Mac via **Mac Catalyst** —
> that's what the sections below describe. The newer **`LChatMac`** target —
> **"Eleven"** — is a *genuinely native* macOS app (no Catalyst) and is the
> current direction for the desktop. Both live in this one `ios/` project and
> share the platform-neutral core (`Crypto`/`Models`/`LChatAPI`/`Keychain`). If
> you're here to work on the Mac app, start with the next section.

## Native macOS app — "Eleven" (`LChatMac`)

A native macOS SwiftUI app, **not Mac Catalyst**. It wraps the existing web
client (`chat.js`) in a `WKWebView` for the message feed + composer — so all
rendering and, crucially, **all encryption stay in the one audited web layer** —
and puts a native shell around it: a Discord-style **server rail** (one icon per
instance, ⌘1–9 to switch, hover for the name), a draggable header, native menus,
and cached webviews so switching instances is instant.

### Run it (the iteration loop)

Requires Xcode 16+ and [`xcodegen`](https://github.com/yonsm/XcodeGen)
(`brew install xcodegen`).

```sh
cd ios
xcodegen generate          # writes LChat.xcodeproj from project.yml
open LChat.xcodeproj
```

In Xcode, choose the **LChatMac** scheme (run-destination menu, top-left) and hit
**⌘R**. Xcode signs it "to run locally" automatically — **no signing team or
Apple account needed**. Edit a Swift file, ⌘R again for an incremental rebuild —
that's the fast loop. Only re-run `xcodegen generate` when `project.yml` or the
file list changes, not on every build. (For web-like hot reload of SwiftUI views,
drop in [Inject](https://github.com/krzysztofzablocki/Inject) — optional.)

Headless compile check (no Xcode UI, ends in `** BUILD SUCCEEDED **`):

```sh
xcodebuild -project LChat.xcodeproj -scheme LChatMac \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

### Using it

Press **⇧⌘N** (or the **+** in the rail), paste an invite link — it's added as
soon as it's a valid link, and the web join flow then asks for your screen name.
Point it at your instance (e.g. `https://lchat.run.garden/join/…`). Hover a rail
icon for its name; ⌘1–9 jump between instances.

### Scaffold caveats (this is a WIP spike)

- **Signing:** built and run **ad-hoc** (no identity needed). Because ad-hoc
  can't mint the entitlement the data-protection Keychain requires, the server
  list is persisted to a JSON file in `~/Library/Application Support/lchat/` and
  the **App Sandbox is off**. A ship build with a real signing identity should
  re-enable the sandbox and switch back to the Keychain (`ChatsStore`).
- **The feed is a webview**, not native — so no native text-selection /
  context-menus / ⌘F *inside the feed* yet. Making the feed native is the next big
  step; see the native-clients plan.
- **Header dragging** on the web header is done by an injected script (a
  `WKWebView` can't be OS-dragged); the top of the rail drags via the system
  title-bar region.
- **Name + icon** ("Eleven", the "11" squircle) are placeholders in a normal
  asset catalog — easy to swap.

## What it does

- **Join** by pasting an invite link (`https://host/join/<token>#k=…`). The host
  is taken from the link — nothing is hardcoded.
- **Read** history + live messages (text, inline images, reply quotes) over the
  `/ws` WebSocket, with auto-reconnect and gap-fill.
- **Send** text and **photos** (downscaled + re-encoded on-device, which also
  strips EXIF/GPS — there is no server-side image proxy).
- **React** (long-press a message → pick from the same six-emoji set the server
  allows) and **reply** (quoted, iMessage-style; the thread link rides inside the
  encrypted payload).

Out of scope for this first cut: push notifications (needs APNs + a paid Apple
developer account + server work) and link-preview cards.

## Build & run

Requires Xcode 16+ and [`xcodegen`](https://github.com/yonsm/XcodeGen)
(`brew install xcodegen`). The `.xcodeproj` is generated, not committed.

```sh
cd ios
xcodegen generate        # writes LChat.xcodeproj from project.yml
open LChat.xcodeproj      # then pick a destination and Run
```

Pick the destination in Xcode's run-destination menu:

- **iPhone/iPad** — a Simulator or a connected device.
- **Mac** — choose "My Mac (Mac Catalyst)".

### Build without launching Xcode

Both variants build straight from the command line — useful for CI or a quick
compile check. `CODE_SIGNING_ALLOWED=NO` skips the need for a signing team; a
successful build ends in `** BUILD SUCCEEDED **`.

```sh
cd ios
xcodegen generate        # if you haven't already

# iOS — compiles against the Simulator SDK (no device or signing needed):
xcodebuild -project LChat.xcodeproj -scheme LChat \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO build

# macOS (Mac Catalyst) — a native build that doesn't touch the iOS Simulator:
xcodebuild -project LChat.xcodeproj -scheme LChat \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

`-derivedDataPath build` puts the products under the gitignored `ios/build/`
instead of a hashed folder in `~/Library/Developer/Xcode/DerivedData/`:

- `ios/build/Build/Products/Debug-iphonesimulator/LChat.app`
- `ios/build/Build/Products/Debug-maccatalyst/LChat.app` (runnable Mac app)

Symlink the deep Mac path somewhere handy to launch it (the `LChat-*.app`
symlink names are gitignored):

```sh
ln -sfn build/Build/Products/Debug-maccatalyst/LChat.app LChat-mac.app
open LChat-mac.app
```

If a Simulator destination can't be resolved (e.g. an out-of-date
CoreSimulator), target the SDK directly instead — swap the `-destination` flag
for `-sdk iphonesimulator`. The Mac Catalyst build is the most reliable headless
gate since it never touches the Simulator service.

To run on a physical iOS device or on the Mac, set your signing team in Xcode
(Signing & Capabilities) — the bundle id is `com.lchat.client`.

### macOS (Mac Catalyst) notes

The Mac app is the same target with `SUPPORTS_MACCATALYST = YES`. Because
Catalyst apps are sandboxed, `LChat/LChat.entitlements` grants
`com.apple.security.network.client` — **without it the Mac app cannot connect to
the server at all** (REST or WebSocket). The Keychain, photo picker, and share
sheet all work under the sandbox as-is.

The Mac variant is also the most reliable headless build gate — see
[Build without launching Xcode](#build-without-launching-xcode) above.

Composer keys on the Mac: **Return sends** (matching the web app on desktop) and
**Shift+Return inserts a newline**. The field keeps focus after each send, so you
can fire off several messages without clicking back in.

### Testing against a local server

`NSAllowsLocalNetworking` is enabled so you can point the app at a `go run .`
instance over plain HTTP on the LAN/loopback. In production, instances are HTTPS
and no ATS exception is needed. Mint an invite from the admin console, then paste
that `…/join/…#k=…` link into the app's join screen.

## How it maps to the server

| iOS file | Responsibility | Web counterpart |
|---|---|---|
| `Crypto.swift` | AES-GCM via CryptoKit; `iv(12)‖ct‖tag` base64url | `crypto.js` |
| `LChatAPI.swift` | REST: invite, messages, upload, blob, group | `fetch` calls in `chat.js` |
| `ChatSocket.swift` | `/ws` send/receive, ping keepalive, reconnect | WebSocket block in `chat.js` |
| `ChatStore.swift` | decrypt, dedupe, reactions, reply counts | render/state in `chat.js` |
| `Models.swift` | payload shape + `replySnippet` + reaction set | `format.js`, `hub.go` |

The wire format is byte-identical to the web client in both directions
(CryptoKit's `SealedBox.combined` is exactly `iv‖ciphertext‖tag`), so iOS and
browser participants interoperate in the same chat.
