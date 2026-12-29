# Relay — device-test checklist

What to check on real devices before a release. Simulators can't do CallKit
calls, VoIP push, CloudKit or passkeys, so most of this needs two physical
iPhones (A and B) on the newest TestFlight build, plus a third account (C) for
groups and message requests.

"Closed" means swiped away in the app switcher.

## Status (2026-10-11)

Passed on device: 1:1 and group calls through CallKit, answering from the lock
screen with the app closed (after the OFFER-carries-ICE fix), group rings by
VoIP push, mid-call TURN failover to Cloudflare (5–10 s freeze, recovers),
passkey create and sign-in, iCloud backup, safety numbers matching after a
re-sign-in, export-compliance and CloudKit production setup.

Not yet verified: everything marked ☐ below.

## Accounts and sign-in
- ✅ Sign up without an email (passkey only): trade-offs screen, recovery key
  shown once and must be acknowledged. (Simulator, 2026-11-06.)
- ☐ Recovery key: view with passkey and with email code; sign out, sign in
  with the key; chat list comes back; "Create New Key" stops the old one.
- ☐ Remove email (account with a passkey): Email shows "None" afterwards,
  Find Me by Email hidden, passkey sign-in still works.
- ☐ Passkey sign-in on a second iPhone restores the chat list. (Passes in the
  simulator, 2026-11-07: sign out, passkey sign-in, chat list and contacts'
  photos come back.)

## Messaging
- ✅ Message requests: C (never chatted with A) messages A. A sees "Message
  Requests", the lock screen says "Sent you a message request", photos show
  "Accept to view", C gets no read receipts. Accept, Delete, Block and
  Block and Report each behave.
- ☐ Group request: C adds A to a new group; it lands in requests.
- ☐ Faster group sends (sender keys under sealed sender): every member of a
  3+ person group receives every message.
- ☐ New chat with someone never messaged (one-time Kyber prekey path).

## Calls
- ✅ 1:1: A closed, B calls, A answers on the lock screen → connects. Reverse.
- ✅ 1:1 with both apps open rings through CallKit.
- ✅ Group call: green pill, lock-screen answer and mute, leave from the pill.
- ☐ Group call: A leaves → B's call ends by itself. A hangs up before anyone
  answers → B stops ringing.
- ☐ Group call screen with 2+ others: black/white background per theme, each
  card shows that person's blurred photo, controls readable in light mode.
- ☐ Call link: host and join both show a system call.
- ☐ A cellular call arriving during a Relay call can hold/end it.
- ✅ Mid-call TURN failover (stop coturn during a call; see the
  `relay-vps-deploy` memory for the commands).

## Location
- ☐ Live location: B keeps getting updates while A's phone is locked (blue
  location indicator shows), and sharing stops when it expires.

## Siri, notifications, Watch
- ☐ Siri send: one Relay card at each step, recent messages, chat theme.
- ☐ Expanded notification shows recent messages and the wallpaper.
- ☐ Watch: chat list with photos, reply, call (rings on the iPhone),
  tapping a notification opens the chat.

## Accessibility (labels are ticked in App Store Connect)
- ☐ VoiceOver and the largest text size on iPad and Apple Watch.

## After the 2026-10-12 security audit
- ☐ Receipts: B offline (app closed, no push wake), A sends; B opens later →
  A sees Delivered, then Read.
- ☐ Group create while B's phone is locked, A sends straight away: B gets the
  message after opening the app (it used to be dropped).
- ☐ Call from someone with no accepted chat: no ring, a "Missed call" line in
  the request. Decline a call, then the caller's late push doesn't ring again.
- ☐ App lock on, open a photo full screen, background past the timeout, come
  back: the lock covers the photo.
- ☐ Panic Mode: hide a chat, message it from B → no notification, badge
  unchanged.
- ☐ Disappearing timer: B changes it → a line in A's chat; turning it off
  sticks.
- ☐ Change account password / remove a passkey asks for Face ID.
- ☐ Restoring after sign-in keeps message requests as requests.

## Sharing (2026-11-03)
- ☐ WhatsApp → chat → Export Chat → Attach Media → Relay: the importer opens,
  guesses who you are and the chat; photos, videos and voice notes arrive;
  nothing is unread; importing the same export again adds nothing.
- ✅ Import a group export into a Relay group (simulator, 2026-11-03): WhatsApp names show on messages
  from people who aren't in the Relay group.
- ☐ Settings → Chats → Import from WhatsApp with an export saved to Files.
- ✅ An invite link tapped inside a Relay chat opens the invite, not the web page.
- ☐ Without Relay installed: open relaymsg.app/add/<you> in Safari → Get Relay
  shows "Invite copied"; install, open Relay → Paste → "@you invited you";
  finish sign-up → the chat with you opens after the welcome screens.
- ✅ Invite link opened before signing in survives quitting the app mid-sign-up.
- ✅ Safari: tap "Open it" once on an invite page; the next invite page opens
  Relay by itself (iOS still asks "Open this page in Relay?").

## Bluetooth and bridging (NEARBY.md)

Two iPhones for the first part, three for the bridge, all on this build with
Bluetooth allowed and **Relay open on screen**. "No signal" means Airplane Mode
with Bluetooth switched back on. A and B have chatted before; C is anyone on
Relay, not necessarily a contact. The simulator has no Bluetooth.

- ☐ Update from the previous build: What's New explains Bluetooth, then iOS
  asks. New account: the explanation comes after the notifications one.
- ☐ A loses signal, B stays online, both in their chat: within about 30 s both
  show "Using Bluetooth". Texts, replies, reactions, edits and unsends cross
  both ways, show "Bluetooth" by the time and turn to delivered.
- ☐ Both lose signal: the same. A photo fails with Retry, and sends after
  signal is back.
- ☐ Signal back on A: no message appears twice, on either phone or on a linked
  iPad; the label goes away after about 10 s.
- ☐ Nobody nearby: "No connection. Texts will send later". Close and reopen
  Relay, then restore signal: the text goes by itself, once.
- ☐ **Bridge.** A has no signal, C is online next to it, B is online far away
  (or has Bluetooth off). A shows "Using a nearby phone's connection". A texts
  B, B replies, both arrive. C sees nothing.
- ☐ Bridge refused: C turns off "Help Nearby Phones", or Low Power Mode on:
  A goes back to waiting.
- ☐ Bluetooth Messaging off on either phone: no link; iOS shows no Bluetooth use.
- ☐ Relay leaves the screen on either phone: the label goes away in seconds.
- ☐ Blocked person, message request, Panic Mode chat, and a safety number change
  not accepted: never "Using Bluetooth".
- ☐ Range, an hour's battery use, and a crowded place (many phones). Not
  measured yet.

## Regression sweep (after any transport or crypto change)
- 1:1 send/reply/receipts, group send, photo send, push wake with the app
  closed, call both ways, sign out and back in.
