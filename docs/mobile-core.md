# 🤖 Shared mobile core and Android preview

The first shared slice lives in `mobile/`, a separate Go module importing the
existing `internal/e2ee` and invite client. It builds one MobileCore XCFramework
and one Android AAR. Native UI and platform lifecycle stay in Swift and Kotlin.

## Boundary

Both Apple and Android now use the same Go AES-GCM seal/open, thread-key unwrap,
message history HTTP transport and WebSocket transport. The Apple adapters replace
the internals of `GroupKey`, `ECIES.unwrap`, `LChatAPI.messages/messagesBefore/
postMessage` and `ChatSocket`; existing callers and native feed rendering remain.
Identity generation, ECIES wrapping, SQLite storage, feed folding, schemas and
flows are still Swift on Apple. This is an extracted chat slice, not a migration
of the entire LChatCore package.

The Android Engine adds invite claiming, key loading, encrypted thread titles,
roster lookup, chat creation, full payload history, message posting, edits/deletes
and encrypted attachment transfer. Deleted-message tombstones are preserved as
metadata and never rendered as failed decryption. Original payloads survive the
boundary, including replies, reactions and attachment descriptors.

Bindings expose primitives, byte arrays and JSON envelopes rather than Go maps
or Swift/Kotlin-specific types. Blocking HTTP calls run off the UI thread. Go
socket callbacks are dispatched to the native UI executor. Native session and
connection generations discard stale callbacks after switching spaces/stopping.
A `ready` event triggers history reconciliation; a successful socket write alone
is not a server acknowledgement. REST sends wait for the stored message ID.

The Go module is separate so the server does not acquire the mobile build tools
or their Go version requirement. `tools/mobile-build.sh` pins Go 1.26.0 and
`golang.org/x/mobile` v0.0.0-20260821190718-4776eadac327, installing the binding
executables into the worktree. The Swift package intentionally requires the
built XCFramework: it cannot silently fall back to an untested implementation.

## Android device preview

Install `artifacts/mobile/Eleven-Android-preview.apk` on Android 8.0 or newer.
It is a signed, standalone debug APK with package ID
`com.elevenmessenger.messenger.android.preview`, separate from any future release.
It includes arm64-v8a, armeabi-v7a, x86 and x86_64 native libraries.

To use an existing identity, create an **add-device link** on a signed-in Eleven
device, enter your existing display name, and paste the complete link into the
Android welcome screen. A regular invite creates a new membership instead.
Keep an existing signed-in member/device online if the new membership needs keys.
Link secrets stay in the URL fragment and are processed on-device.

Implemented:

- Multiple spaces; persisted identities encrypted under Android Keystore; backups disabled.
- Native thread list and chat feed, history pagination and reconnect reconciliation.
- New DMs, groups and Notes; encrypted group names and per-member key wraps.
- Text sending, inline replies, reaction toggling, copy text, edit and delete.
- Attachments up to 20 MB, image viewing and explicit export with the system document picker.
- Photos decoded and re-encoded as JPEG, with orientation applied and metadata stripped.
- Foreground socket lifecycle and retained composer text after a failed send.

Preview boundaries:

- No Android push notifications, background sync, offline send queue or persisted message index.
- No home/passkey sign-in flow; use invite/add-device links.
- No mini-app interfaces, administration, moderation UI, full Markdown rendering,
  inline video playback or threaded-reply navigation. App events are labelled as
  app activity, and thread replies render as inline quotes.
- Android UI polish and complete feature parity remain future work. Existing
  Apple UI features continue to use their current presentation/state code.
- Tests cover emulators and a signed iPhone build; physical Android device
  behaviour and real APNs notification-extension delivery need device testing.

## Review status

This is a preview branch. Before merging, wire `tools/mobile-build.sh apple`
into the Apple release scripts and Xcode Cloud post-clone hook (and the native
GitHub build workflow if it is re-enabled). Those entry points currently assume
the generated XCFramework already exists. The documented `tools/dev build mac`,
`build ios`, and `build ios-simulator` commands generate it first.

## Build and tests

Install Xcode, xcodegen, Go, a JDK (17 or 21) and the Android command-line tools.
Set `JAVA_HOME` and `ANDROID_HOME` when they differ from the local defaults. Install
Android platform 35, build-tools 35.0.0 and NDK 28.2.13676358. The Gradle wrapper
pins 8.11.1 with its distribution SHA-256; AGP is 8.9.2 and Kotlin is 2.1.20.

```sh
./tools/dev build core-apple       # required before opening the Swift package directly
./tools/dev build ios-simulator
./tools/dev build ios              # signed iPhone build
./tools/dev build android          # AAR + installable app-debug.apk
./tools/dev test android-lint      # Android API/manifest checks
./tools/dev test core              # Go race tests and shared web crypto fixture
./tools/dev test mobile-stack      # real server/router + Go binding surface
./tools/dev test native            # Apple core/crypto/event vectors
./tools/dev test web
```

Device integration tests use only synthetic identities and a throwaway database
owned by the existing Go server test harness. They do not read developer sessions
or contact real member spaces. The fixture contains test-only secrets, is written
with mode 0600, and must never be committed. Start the rig in another terminal:

```sh
./tools/dev test mobile-rig /tmp/eleven-mobile-fixture.json
# Use the UUID of a fresh, isolated iOS simulator. The invite is single-use;
# subsequent runs can reuse that simulator's already-joined identity.
./tools/dev test ios-mobile /tmp/eleven-mobile-fixture.json IOS_SIMULATOR_UUID
./tools/dev test android /tmp/eleven-mobile-fixture.json ANDROID_DEVICE_SERIAL
./tools/dev test mobile-web /tmp/eleven-mobile-fixture.json
ELEVEN_MOBILE_FIXTURE=/tmp/eleven-mobile-fixture.json ./tools/dev test native
# Stops the server and releases the temporary database:
touch /tmp/eleven-mobile-fixture.json.stop
```

Android tests push the fixture over stdin into the preview's app-private files,
reverse only the synthetic server port, and remove the fixture after testing.
They check JNI crypto/tamper rejection, encrypted identity persistence, real-server
send/receive/history/edit/delete/reconnect/attachment round trips, and opening a
native chat, reacting and sending through the actual UI. The Swift binding test
checks encryption, HTTP, socket echoes and history through the app's adapters;
the iOS UI test joins the synthetic space and sends from the existing native feed.
