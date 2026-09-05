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

The web UI and native app catalogue entry are included. Native device navigation
and appearance require device verification.

## Validation

`go test . -run TestContribute` checks ownership, admin boundaries, enablement,
retry replacement and preservation of organiser follow-up.
`node --test test/contribute.test.mjs` checks actual recipient encryption, Other,
retired choices and successful-save-before-chat ordering. It runs in `npm test`.
