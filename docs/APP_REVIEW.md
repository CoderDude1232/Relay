# Release prep — App Review package

Morgan does the Apple-portal steps (his Apple ID owns team HK396F3767).

(iCloud Backup and its CloudKit schema were retired: messages are backed up
with the account on the relay, so there is nothing to deploy in CloudKit.)

## 2. Demo accounts for App Review (owner creates, then the server marks them)

Two accounts, so the reviewer can message between them. Once marked as demo they
can only reach each other (real users can't find them), their login can't be
changed, and "Delete Account" resets them instead of deleting (see
`server/README.md` "Demo accounts").

1. On a spare device/simulator: *Continue with Email* →
   `ethandaly525+relayreview1@gmail.com` (codes arrive in the normal inbox) →
   username e.g. `relay_review_a` → Profile → Account → **Account Password**.
2. Same again with `+relayreview2` → `relay_review_b`.
3. Mark both as demo with the SQL in `server/README.md` ("Demo accounts").
4. From A, start a chat with `relay_review_b` and exchange a few messages and a
   photo, so the reviewer sees a real conversation.
5. Simplest for Apple: the **review code** (in 1Password; on the server at
   `/opt/relay/demo-code`). Sign in → *Sign in with a review code*. The first
   device gets one demo account, a second device the other, and each already
   has a chat with the other demo account. (Email sign-in sends a code to our
   inbox, so it's no use to a reviewer; the review code is the way in.) Don't
   use the accounts yourself during review: each sign-in signs the other
   device out.

## 3. App Store Connect: TestFlight external testing (Morgan)

App Store Connect → Apps → **Relay: Private Messenger** → **TestFlight**.

**Test Information** (left sidebar):
- Beta App Description: the "What is Relay" text below
- Feedback Email: `support@relaymsg.app`
- Marketing URL: `https://relaymsg.app`
- Privacy Policy URL: `https://relaymsg.app/privacy`

**Beta App Review Information:**
- Contact: Morgan Daly, his phone, `support@relaymsg.app`
- Sign-in required: **Yes**. Username = `review code`, Password = the review
  code (the notes explain where to enter it)
- Review Notes: paste the notes below

Then **External Testing** → **+** → new group (e.g. "Public Beta") → add the latest
build → fill in "What to Test" → **Submit for Review**. The first external build
waits for Beta App Review (usually under a day); later builds are often approved
automatically.

## What is Relay (Beta App Description)

Relay is a private messenger. Messages, photos, voice notes, calls and group
chats are end-to-end encrypted with the Signal Protocol, so only the people in
the conversation can read them. Sign up with Apple, Google, a phone number,
email, or just a username and a passkey. Relay's servers never see your messages, your contacts or who
you talk to.

## What to Test (TestFlight)

Thanks for testing Relay! Please try:
- Signing up (Apple, Google, phone, email, or just a username) and choosing a username
- Messaging someone by username, link or QR code: text, photos, voice notes, polls, live location
- Voice and video calls
- Group chats
- Sign out and back in: your chats, messages and contacts' photos should come back
- Passkeys, two-step verification and the recovery key (Profile → Account)

Report problems with TestFlight's screenshot feedback, or email support@relaymsg.app.

## Review Notes (paste into Beta App Review / App Review)

Relay is an end-to-end encrypted messenger (Signal Protocol). Our servers can't
read message content, so there is nothing for us to moderate centrally; users
are protected with the tools listed below.

SIGN IN: On the welcome screen tap "Already have an account? Sign in", then
"Review Code" at the bottom, and enter the review code above. The first device
gets one demo account and a second device the other; each already has a
conversation with the other. Signing in on a new device signs out the
account's other devices (a security feature). New accounts can be created with
Sign in with Apple, Google, a phone number or email (one-time codes), or just
a username and a passkey.

TO TRY MESSAGING: Tap the compose button (top right of Chats) and enter a
username. The demo account already has a conversation, and "Note to Self" works
without a second person.

USER SAFETY (Guideline 1.2):
- Report: open a chat → tap the contact's name → "Report …". Reports go to
  support@relaymsg.app; message content is included only if the reporter chooses
  to share it. Groups: group info → "Report Group".
- Block: the contact's card → "Block". Manage under Profile → Chats → Blocked Contacts.
- Message requests: a message from someone the user hasn't chatted with lands
  in "Message Requests", where it can be accepted, deleted or blocked; the
  sender can't see read receipts, name or photo until it's accepted.

ACCOUNT DELETION (5.1.1(v)): Profile → Account → Delete Account (for the
demo accounts this button reads "Reset Demo Account"). This deletes the account
on our server and its sign-in record, and revokes the Sign in with Apple token.

OPTIONAL PRIVACY FEATURE (disclosed per 2.3.1): "Panic Mode" lets a user hide
selected chats behind a PIN. Turn it on in Profile → Security → Panic Mode,
then long-press a chat → "Hide in Panic Mode"; the lock icon in the Chats
header reveals hidden chats with the PIN.

PERMISSIONS: Camera (video calls, photos, QR scanning), Microphone (calls,
voice notes), Photos (saving received photos), Contacts (optional: finds
friends with blinded lookups; the address book is never uploaded), Location
(only when the user shares a location in a chat, or opts in to showing an
approximate region on their own devices' names), Face ID (app lock and
passkeys), Siri and Speech Recognition (Siri messages and voice-note
transcription, on device), Bluetooth (texting people nearby with no signal; see
below).

BLUETOOTH: with Relay open on two iPhones whose users have chatted, texts go
straight between them over Bluetooth when one has no internet connection. A
phone with a connection can also pass on an encrypted message for a nearby Relay
user who has none; it can't read it. Both are on by default after the permission
prompt and can be turned off in Profile → Privacy. Relay uses Bluetooth only
while it's on screen (no background mode) and never shows who is nearby. To try
it: put one phone in Airplane Mode, turn Bluetooth back on, and open the same
chat on both.

BACKGROUND LOCATION (UIBackgroundModes "location", 2.5.4): used only for live
location sharing, which the user starts explicitly in a chat (+ → Location →
"Share for" 15 minutes, 1 hour or 8 hours → Start). While it
runs, iOS shows the blue location indicator and a Live Activity on the Lock
Screen; it stops when the timer ends or the user taps Stop. Relay only asks for
"While Using" permission and never collects location in the background
otherwise. Shared locations are end-to-end encrypted to the chat; Relay's
servers can't see them. To try it: open the demo chat → + → Location → pick a
duration → Start.

VOICE AND VIDEO CALLS use CallKit and VoIP push only to ring for incoming
Relay calls.

SHORTCUTS, SIRI AND FOCUS: "Send Message", "Start Call" and "Open Chat" need
the device unlocked. The Focus filter (Settings → Focus → a Focus → Relay)
lets the user choose which chats show and notify during that Focus.

ENCRYPTION: Standard algorithms only (Signal Protocol / AES / ECDH via libsignal
and Apple CryptoKit), used to protect user communications.

## Before public release — legal/compliance, not App Review

- ~~**libsignal is AGPL-3.0.**~~ Done 2026-10-10: the repo is public under
  AGPL-3.0 (github.com/CoderDude1232/Relay) and relaymsg.app/source links it.
- **Export compliance:** answered in App Store Connect 2026-10-10: standard
  algorithms, mass-market exemption, no documents required. That matches
  `ITSAppUsesNonExemptEncryption = NO` in `Info.plist`, so later builds skip the
  questionnaire.