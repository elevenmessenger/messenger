// The joiner welcome conversation as DATA (docs/conversation-scripts.md) —
// Eleven greeting a new member: passkey FIRST (so the ceremony's round-trip
// lands mid-conversation, not on "all done"), then name, profile photo, and
// the finish chips. The engine (flow.js) interprets it; welcome.js binds it to
// the host bridge. JSON-pure (test-enforced): this is the document the server
// will ship to native interpreters.
export default {
  schema: 1,
  flow: "welcome",
  entry: "hello",
  // A name given on home's shared join step (namedAtJoin) answers the name
  // step without making this a resumed run — they've never been greeted.
  resumedIf: { any: ["done.access", "done.name", { all: ["bridge.myName", "!namedAtJoin"] }] },
  // The passkey RETURN leg gets its own richer ack in the access step's entry,
  // so it skips the generic re-greeting.
  resumeUnless: { all: ["bridge.enrolled", "!done.access"] },
  resumeSay: "Welcome back — let's pick up where we left off.",
  steps: [
    {
      id: "hello",
      skipIf: ["resumed"],
      // Assume nothing: say what this place IS, who runs it, and what the
      // encryption means for them — in lock-and-key terms, not jargon.
      bubbles: [
        {
          text: [
            "Welcome! 👋 I'm Eleven, your guide here.\n\n",
            { if: "inviterName", text: "{inviterName} invited you to {space.name|this space}" },
            { if: "!inviterName", text: "You've been invited to {space.name|this space}" },
            " — a private, invite-only chat space. It isn't a big platform with accounts and feeds: it's a small server ",
            { if: "adminName", text: "run by {adminName}" },
            { if: "!adminName", text: "run by one of its members" },
            ", just for the people in it.\n\n",
            "Everything here — messages, photos, even names — is locked with keys only members hold, so nobody outside a chat can ever read it. Not the server, and not whoever runs it.",
          ],
        },
      ],
      auto: "access",
    },
    {
      id: "access",
      entries: [
        {
          // Native shells (iOS/Mac) WITH a live Eleven session: access is
          // already secured by that sign-in — the app pushed this space into
          // its vault as it joined — so the ask is moot.
          if: { all: ["native", "bridge.homeSignedIn"] },
          recordIfNew: { label: "Your access is already secured by your Eleven sign-in", value: "native" },
          goto: "name",
        },
        {
          if: { any: ["bridge.enrolled", "done"] },
          recordIfNew: { label: "Signed in — your access is safe", value: "passkey" },
          // Just back from the sign-in ceremony: acknowledge it worked, then
          // move on — a separate bubble, so the ack lands before the question.
          // Covers BOTH arrivals: the mid-conversation return leg AND a joiner
          // who signed up before the conversation started (signup-first join) —
          // so no "welcome back", which reads wrong when nobody left.
          sayIfNew: "Great — you're signed in, so your access is safe. 🔒 Let's continue.",
          goto: "name",
        },
        // Nowhere to sign in: a self-hosted space with no home server (#1377),
        // or a native host that wired no sign-in. The ask would be a dead-end
        // chip — record where the access actually lives and carry on.
        {
          if: "!bridge.canEnrol",
          recordIfNew: {
            label: { if: "native", then: "Your access lives on this device", else: "Your access lives in this browser" },
            value: "local",
          },
          goto: "name",
        },
      ],
      // The sign-in returns asynchronously (a redirect back, tabbing back from
      // a system browser, or a native sheet closing); auto-detect it on either
      // signal and carry on without a manual "Continue" tap.
      settle: { when: { any: ["bridge.enrolled", "bridge.homeSignedIn"] } },
      // One bubble, chips attached — context and ask together, so the opening
      // run is two messages (intro + this), not three. The member-facing word
      // is "sign in" — never the mechanism (passkeys, backups).
      bubbles: [
        {
          // Segments, so only the noun changes between surfaces (see the
          // setup flow's keys step).
          text: [
            // 🤖 A signed-in join whose save didn't land (bridge.saveOwed):
            // they JUST signed in, so the ordinary pitch would read as if
            // they hadn't — say what actually happened, and offer the retry.
            { if: "bridge.saveOwed", text: "One thing first: you signed in to Eleven, but this space isn't saved to your Eleven account yet. For now, your key to it lives only in this browser. 🔑\n\nTap Retry and I'll save it, and you'll be brought straight back." },
            { if: "!bridge.saveOwed", text: "Before anything else, let's make sure you can't lose your way in. 🔑\n\n" },
            { if: { all: ["!bridge.saveOwed", "native"] }, text: "Your access to this space lives in a key that exists only on this device — there's no username or password, and nobody can reset it for you. If you lose the device, your access goes with it.\n\n" },
            { if: { all: ["!bridge.saveOwed", "!native"] }, text: "Your access to this space lives in a key that exists only in this browser — there's no username or password, and nobody can reset it for you. If this browser's data is cleared, your access goes with it.\n\n" },
            { if: { all: ["!bridge.saveOwed", "native"] }, text: "Sign in with Eleven and your access is safe — it's saved to your account, and every device you sign in on can open this space." },
            { if: { all: ["!bridge.saveOwed", "!native"] }, text: "Sign in with Eleven and your access is safe — one tap, your face or fingerprint, and you'll be brought straight back so we can carry on." },
          ],
        },
      ],
      chips: [
        {
          label: { if: "bridge.saveOwed", then: "Retry", else: "Sign in (recommended)" },
          advancing: false,
          effect: { verb: "savePasskey" },
          probe: { afterMs: 1500, unless: { any: ["bridge.enrolled", "bridge.homeSignedIn"] }, goto: "access-waiting" },
        },
        {
          label: "Not now",
          spent: "Skipped",
          effect: { verb: "deferBackupReminders" },
          record: { label: "Skipped signing in for now", value: "skipped" },
          ack: "No problem — I'll nudge you again in a day or so.",
          goto: "name",
        },
        // The fast path for people in a hurry: one form with every question at
        // once, ending in the same sign-in. Lives on this step deliberately —
        // its settle (bridge.enrolled) is what carries the flow on after the
        // form's fast-filled records + sign-in hand-off.
        {
          label: "Fill in a form instead",
          trailing: true,
          advancing: false,
          effect: { verb: "openQuickForm" },
        },
      ],
    },
    {
      id: "access-waiting",
      // The ceremony may confirm while we sit here (the completion poll flips
      // the flag) — re-enter access so its entry records + acks, no tap needed.
      settle: { when: { any: ["bridge.enrolled", "bridge.homeSignedIn"] }, goto: "access" },
      bubbles: [{ text: "I'll wait here while you finish signing in. When you're done, tap Continue." }],
      chips: [
        {
          label: "Continue",
          record: {
            step: "access",
            label: {
              if: { any: ["bridge.enrolled", "bridge.homeSignedIn"] },
              then: "Signed in — your access is safe",
              else: "Signed in (in this browser)",
            },
            value: "passkey",
          },
          ack: "Perfect — you're all set. 🔒",
          goto: "name",
        },
        {
          label: "It didn't work — skip for now",
          spent: "Skipped",
          effect: { verb: "deferBackupReminders" },
          record: { step: "access", label: "Skipped signing in for now", value: "skipped" },
          ack: "No problem — I'll nudge you again in a day or so.",
          goto: "name",
        },
      ],
    },
    {
      id: "name",
      skipIf: ["done", "bridge.myName"],
      skipTo: "photo", // past name-email, the confirm step (see setup.flow.js)
      bubbles: [
        {
          text: "{ack?}First things first — what should folks here call you? Reply with your name.",
          key: "q-name",
          label: "Your name:",
          hint: "e.g. Finn Wolfhard",
        },
      ],
      chips: [
        {
          if: "suggested",
          label: "I'm {suggested}",
          set: { "vars.answer": "{suggested}" },
          effect: { verb: "setMyName", args: ["$answer"] },
          record: { label: "noted: you're {vars.answer}", value: "$answer" },
          ack: "Lovely to meet you, {vars.answer}! 🤝",
          goto: "photo",
        },
      ],
      // Same guard as setup's name step: an email typed here would become the
      // name everyone in the space sees (flow.js input.confirm).
      input: { kind: "text", required: true, maxLen: 32, clean: "name", confirm: { when: "email", goto: "name-email" } },
      effect: { verb: "setMyName", args: ["$answer"] },
      on: {
        ok: {
          record: { label: "noted: you're {vars.answer}", value: "$answer" },
          ack: "Lovely to meet you, {vars.answer}! 🤝",
          goto: "photo",
        },
      },
    },
    {
      id: "name-email",
      bubbles: [
        {
          text: "That's an email address — is that what you'd like to be called here? It's the name everyone in this space sees.",
          key: "q-name-email",
        },
      ],
      chips: [
        {
          label: "Use it anyway",
          spent: "Kept",
          effect: { verb: "setMyName", args: ["$answer"] },
          record: { step: "name", label: "noted: you're {vars.answer}", value: "$answer" },
          ack: "Righto — {vars.answer} it is. 🤝",
          goto: "photo",
        },
        { label: "Type a different name", spent: "Changed", goto: "name" },
      ],
    },
    {
      id: "photo",
      // Native v1: no attachment flow in the conversation composer — the
      // profile photo lives in your profile there.
      skipIf: ["done", "native"],
      skipTo: "finish",
      bubbles: [
        {
          text: "{ack?}Want to add a profile photo? Only members of this space can see it — like everything else here, it's encrypted.",
          key: "q-photo",
        },
        {
          text: "Send me a photo — tap the + next to the message box, or just drag a picture into the chat, and hit send. If you type a message with it, I'll keep that as the photo's description. Or skip for now.",
          attachHint: "Optional: describe your photo",
        },
      ],
      chips: [
        {
          label: "Skip for now",
          spent: "Skipped",
          cancelInput: true,
          set: { "vars.skippedPhoto": true },
          // Recorded so a resume (notably the passkey return leg) doesn't
          // re-ask a step the person already waved away. A skip is an answer.
          record: { label: "skipped the profile photo", value: "skipped" },
          goto: "finish",
        },
      ],
      input: {
        kind: "photo",
        reject: { text: "Send it as a picture — tap the + next to the message box or drag one in — or tap Skip.", local: true },
      },
      effect: { verb: "adoptProfilePhoto" },
      on: {
        ok: { goto: "photo-preview" },
        nokey: {
          say: "One sec — I'm still finishing your secure setup. Try sending it again in a moment, or skip for now.",
          local: true,
          ask: "Ready when you are — send that photo again, or skip it.",
        },
        error: {
          say: "Hmm, I couldn't use that one — try another?",
          local: true,
          ask: "Of course! Send me another one whenever you're ready — and pop a message with it if you'd like a description. 📷",
        },
      },
    },
    {
      id: "photo-preview",
      // The preview is a client-only notice: the photo is an encrypted blob,
      // so its decrypted object URL can't ride a persisted event.
      bubbles: [
        {
          text: "Here's how it looks. Happy with it, or want to try another?",
          img: "$myAvatar",
          imgAlt: "Your profile photo",
          imgRound: true,
          local: true,
        },
      ],
      chips: [
        {
          label: "Keep this photo",
          spent: "Kept",
          record: { step: "photo", label: "set your profile photo" },
          goto: "finish",
        },
        {
          label: "Use a different photo",
          gotoAsk: {
            step: "photo",
            text: "Of course! Send me another one whenever you're ready — and pop a message with it if you'd like a description. 📷",
          },
        },
      ],
    },
    {
      id: "finish",
      // The completion marker: hosts without the web's localStorage flag (the
      // native embed) read this recorded step to know the conversation is
      // over and must not re-arm.
      record: { label: "You're all set", value: "done" },
      effects: [{ verb: "markWelcomeDone" }],
      bubbles: [
        {
          text: [
            { if: "vars.skippedPhoto", text: "No problem — you can add one anytime from your profile.\n\n" },
            "That's it — you're all set. 🎉 Enjoy {space.name|this space}!",
            // Open groups: existence only, never names — a locked level's name
            // stays sealed by design, and the directory is one tap away.
            {
              if: "openGroups",
              text: "\n\nThis space also has open groups anyone here can join — have a look around whenever you like.",
            },
            // The one honest parting warning for someone who chose "Not now":
            // plain consequences, no mechanism talk, and the way out right there.
            // Device words natively, browser words on the web — the same split
            // as the access step's pitch.
            {
              if: { all: ["!accessBackedUp", "bridge.canEnrol", "native"] },
              text:
                "\n\nOne more reminder before you go: you haven't signed in yet, so your access to this space lives only on this device — if you lose it, there's no way back in. Sign in any time and you're safe.",
            },
            {
              if: { all: ["!accessBackedUp", "bridge.canEnrol", "!native"] },
              text:
                "\n\nOne more reminder before you go: you haven't signed in yet, so your access to this space lives only in this browser — if it's cleared or lost, there's no way back in. Sign in any time and you're safe.",
            },
          ],
          key: "q-finish",
        },
        // 🤖 Get the app: the web's parting pointer to the native app for THIS
        // device (appOffer — the host's read of the browser: iPhone/iPad → the
        // TestFlight beta, Mac → the DMG; unset on every other device, so the
        // line simply isn't there). Never natively — they're already in it.
        // It rides the finish rather than a step of its own on purpose: no
        // extra question stands between a new member and their first chat,
        // and because finish records its completion marker on ARRIVAL, no
        // resume anywhere ever consults this device-local read (the #1179
        // trap: a step skipped on a device signal, never recorded, so two
        // clients disagree about where the conversation is).
        // The promise goes only to members whose access is saved to their
        // account — for anyone else "pick up where you left off" isn't true.
        {
          if: { all: ["!native", "appOffer.kind"] },
          text: [
            "Eleven also has an app for your {appOffer.device}.",
            { if: "accessBackedUp", text: " Install it and sign in with the same Eleven account, and you'll pick up right where you left off." },
            { if: "!accessBackedUp", text: " Once it's installed, tap Open the app and I'll hand this space straight over to it." },
          ],
          key: "q-app",
        },
        { text: "Where would you like to start?" },
      ],
      chips: [
        // The parting reminder's action — finish-line chips stay live, and the
        // completion poll picks the sign-in up even after the flow has ended.
        { if: { all: ["!accessBackedUp", "bridge.canEnrol"] }, label: "Sign in", advancing: false, effect: { verb: "savePasskey" } },
        {
          if: { all: ["hasPendingThread", "inviterName"] },
          label: "Say hi to {inviterName}",
          advancing: false,
          effect: { verb: "openPendingThread" },
        },
        {
          if: { all: ["hasPendingThread", "!inviterName"] },
          label: "Open your first chat",
          advancing: false,
          effect: { verb: "openPendingThread" },
        },
        { if: "openGroups", label: "Browse open groups", advancing: false, effect: { verb: "openDiscover" } },
        // The tour is the web's guided overlay — web-only for now.
        { if: "!native", label: "Take the tour", advancing: false, effect: { verb: "startTour" } },
        // 🤖 The app chips (see the q-app bubble). Finish-line chips, so they
        // stay live for a second try, and each opens OUTSIDE the conversation
        // (a new tab for the download; the app's own confirm for the
        // hand-over) — the chat never navigates away. They record nothing:
        // the conversation is already over and recorded (finish, above), a
        // download isn't conversation state, and a record needs a real step
        // to name (the flow-purity test forbids dangling targets).
        {
          if: { all: ["!native", "appOffer.kind"] },
          label: "Get the {appOffer.device} app",
          advancing: false,
          effect: { verb: "getApp", args: ["{appOffer.kind}"] },
        },
        {
          if: { all: ["!native", "appOffer.kind"] },
          label: "Open the app",
          advancing: false,
          effect: { verb: "openInApp" },
        },
        // "Where would you like to start?" needs an answer that ISN'T a
        // destination: most people are finished, and every chip pointing
        // somewhere else made leaving feel like the one thing on offer.
        // Advancing (so it spends itself), and it says the thing out loud —
        // you're set up, nothing is outstanding, Eleven is here if you want it.
        { label: "Done for now", spent: "Done", say: "You're all set. 👍 I'm here whenever you want me — just say hello, or type `/` to see what I can do." },
      ],
      // 🤖 Not the end: the phrase nudge trails it (below). Finish has
      // already recorded "done" and run markWelcomeDone on arrival, so no
      // boot ever re-opens the welcome for the nudge's sake — it shows once,
      // live, the setup flow's plans-beat shape.
      auto: "phrase-nudge",
    },
    // 🤖 The phrase nudge (docs/onboarding-flows/phrase § H, decision 5): a
    // trailing beat after "you're all set", when the host says it's due —
    // web: the member came back from home signed in (key=1) and hasn't
    // snoozed it here; home itself decides at "Make a phrase" time whether
    // they're already covered (phrasenudge.js). Native: this device is the
    // vault's only key and there's no phrase (server's word), not snoozed.
    // The words make no device claim: they persist into the shared log and
    // must read true on every client. Every outcome records onto
    // "phrase-nudge", silently (empty labels project nothing), so a
    // re-derive anywhere agrees it's answered.
    {
      id: "phrase-nudge",
      entries: [
        { if: "done", goto: "welcome-end" },
        { if: "!phraseNudge", goto: "welcome-end" },
        { if: "!native", goto: "phrase-nudge-web" },
        // The native sheet closed with a phrase saved (the settle re-enters).
        {
          if: { all: ["vars.phraseOpened", "bridge.hasPhrase"] },
          recordIfNew: { label: "", value: "made" },
          sayIfNew: "Done. Your phrase can now open your spaces on any device. I never see it, so keep it somewhere safe.",
          goto: "welcome-end",
        },
      ],
      settle: { when: { all: ["vars.phraseOpened", "bridge.hasPhrase"] } },
      bubbles: [
        { text: "One last thing. Make a secure phrase so you can always get back into your spaces, even if you lose this device — not even I keep a spare.", key: "q-phrase-intro" },
        { text: "A phrase is a spare key that only you keep: a few words your password manager can save. Want to make one? It takes a minute.", key: "q-phrase" },
      ],
      chips: [
        // Natively the card opens as a sheet, in place; the settle above
        // carries on once it's saved, and a cancelled sheet leaves both
        // chips live to try again.
        { label: "Make a phrase", advancing: false, set: { "vars.phraseOpened": true }, effect: { verb: "makePhrase" } },
        {
          label: "Not now",
          spent: "Not now",
          effect: { verb: "snoozePhraseNudge" },
          record: { label: "", value: "later" },
          say: "No problem. You can make one any time from Ways to unlock.",
          goto: "welcome-end",
        },
      ],
    },
    // 🤖 The web's twin of the beat, without the settle (nothing on a
    // space's origin can see the phrase being made on home): "Make a
    // phrase" opens home in a new tab — the chip's tap — and the
    // conversation is done here.
    {
      id: "phrase-nudge-web",
      entries: [{ if: "done.phrase-nudge", goto: "welcome-end" }],
      bubbles: [
        { text: "One last thing. Make a secure phrase so you can always get back into your spaces, even if you lose this device — not even I keep a spare.", key: "q-phrase-intro" },
        { text: "A phrase is a spare key that only you keep: a few words your password manager can save. Want to make one? It takes a minute.", key: "q-phrase" },
      ],
      chips: [
        {
          label: "Make a phrase",
          spent: "Make a phrase",
          effect: { verb: "makePhrase" },
          record: { step: "phrase-nudge", label: "", value: "opened" },
          goto: "welcome-end",
        },
        {
          label: "Not now",
          spent: "Not now",
          effect: { verb: "snoozePhraseNudge" },
          record: { step: "phrase-nudge", label: "", value: "later" },
          say: "No problem. You can make one any time from Ways to unlock.",
          goto: "welcome-end",
        },
      ],
    },
    { id: "welcome-end", end: true },
  ],
};
