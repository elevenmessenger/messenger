# Contribute

Open `/contribute`, or configure Contribute in Admin alongside Donations. Choose
an open, ungated support group and optionally add contribution choices, one per
line. Enable Contribute to accept offers. Other and Donate money are permanent
choices; Donate opens the existing `donations` app without creating an offer or
handling payment here. No additional opening-on-join hook is installed.

Members select one or more ways to help, enter details and optional availability,
and save. Other requires a description. The support-group button appears only
after a successful save and joins the member to the configured open group before
opening it. Offers can be updated or paused. Disabling the app stops new saves
but preserves the organiser pool.

Admins see the pool in Contribute, filter by contribution, assign an organiser,
set a status for each selected contribution, and save private notes. Refresh
fetches current offers. Follow-up is separate from member edits so an updated
offer does not erase notes. Concurrent edits use the last saved version.

## Storage and privacy

The host bridge encrypts configuration with the instance key. Each member offer
is sealed separately to the member and current admins' public keys, following
the moderation-report encryption pattern. Follow-up is sealed only to admins.
The server stores opaque blobs keyed by member/recipient and enforces membership,
admin role, app enablement, recipient roles and payload limits. App content does
not enter shared thread events or payment metadata.

New admins cannot decrypt past offers; members must save their offers again to
include them. Demoted admins lose API access but cannot be made to forget data
already received. Group chat messages follow the group's ordinary visibility;
they do not automatically contain the member's offer or organiser notes.

## Native integration

The app uses the shared interface inside the native iOS and Mac shells. A bounded
`contributeRead` bridge fetches only the member's offer or the admin pool from the
current instance and decrypts it with the native private key. Neither the private
key nor an arbitrary-ciphertext decryption operation is exposed to the webview.
Saving still seals to public keys in JavaScript.

Support chat and member-message actions hand off to native navigation, scoped to
the originating instance. Support chat joins complete before that handoff; native
refreshes its thread list so newly joined groups can open. Donate uses the existing
native app-thread opener.

## Validation

`go test ./internal/messenger -run TestContribute` checks ownership, admin boundaries, enablement,
retry replacement and preservation of organiser follow-up.
`node --test test/contribute.test.mjs` checks actual recipient encryption, Other,
retired choices and successful-save-before-chat ordering. It runs in `npm test`.

Native checks: `swift test --package-path ios/LChatCore --filter ContributeNativeTests`.
Both app targets build with `xcodebuild` (LChat for iOS Simulator, LChatMac for Mac).
The opt-in `ContributeUITests` simulator test takes
`TEST_RUNNER_CONTRIBUTE_LINK` and `TEST_RUNNER_CONTRIBUTE_THREAD` for a disposable
localhost fixture with Contribute enabled and an open support group configured.
Use an ad-hoc signed simulator build (`CODE_SIGN_IDENTITY=-`); unsigned builds
cannot reliably persist the fixture identity in Keychain across launches.
The test saves an Other offer, opens support chat, cold-reloads the offer and
opens Donate.

Verified on 2026-09-05: iPhone 17 Pro simulator (iOS 26.5) passed the full UI
flow with an ad-hoc signed build; both iOS and Mac targets built successfully;
three native crypto tests and the JavaScript suite passed. Mac navigation was
compiled but has not been manually exercised on a Mac. No physical device or
live payment was used.
