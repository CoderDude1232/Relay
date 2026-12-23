# Admin panel: design

Status: stages 1 and 2 deployed 2026-12-18; stage 3a and the relay side of 3b built. Nothing here changes the wire
format or the app until the stage that says so. Operational detail:
`server/README.md`, "Admin panel".

## Why

Running Relay today means SSH and SQL. In particular, abuse reports have no
read API ("query the table directly", `server/README.md`), and App Review
expects reports to be acted on promptly (guideline 1.2). A small web panel
makes the routine jobs quick: is the relay healthy, what is it costing, what
has been reported, and (later) suspending or deleting an abusive account.

## What it must never be able to do

The panel is the most attractive target we run, so its powers are kept far
below the relay's. It can't, by design and by database grants:

- Read or change keys: identity keys, prekeys, Kyber prekeys, envelope keys,
  auth keys, PIN-guard keys, the key transparency log, the tunnel key, the
  sealed-sender trust key.
- Read message queues, attachments, history segments or profiles (all
  ciphertext anyway).
- Send anything to a user or device: no messages, pushes, nuke commands or
  device removals.
- Sign in as a user, or mint certificates, tokens or invites.
- Change relayd's configuration or deploy anything. Config stays in systemd
  units changed over SSH.
- See IP addresses. The database holds none (relayd uses them only in
  memory, hashed, for rate limits), and the panel records none.

If the panel is fully compromised, the worst outcome should be: the
attacker reads aggregate stats and abuse reports, and suspends, deletes or
bans accounts until it's noticed (each needs a passkey tap, so it needs the
admin's passkey too, not just a stolen session). It can't read anyone's messages or impersonate
them.

## Shape

```
browser ── Cloudflare Access ── Cloudflare Tunnel ── relayadmin (127.0.0.1)
                                                         │  Postgres role relayadmin
                                                         │  relayd admin socket (status; actions in stage 3)
                                                         ▼
                                                      PostgreSQL
```

- **One Go binary, `server/cmd/relayadmin`**, with its code in
  `server/internal/admin`. HTML rendered on the server; the only script is
  the WebAuthn call. No npm build, no third-party scripts, nothing on
  Cloudflare Pages, nothing in Relay-Web. Its source can live in this public
  repo: its security doesn't depend on the code being secret.
- **Runs on the API box as its own systemd unit and system user**
  (`relayadmin`), listening on `127.0.0.1` only. No new inbound port.
- **Reached only through a Cloudflare Tunnel** (`cloudflared`, outbound from
  the box) to `admin.relaymsg.app`. No DNS record points at the origin, so
  the origin IP stays out of DNS as before.
- **Its own Postgres role, `relayadmin`**, with only the grants listed under
  "Database". relayd's role is unchanged.

## Sign-in: three layers

1. **Cloudflare Access** in front of the hostname. One allowed identity, with
   a policy that requires a security-key login at the identity provider.
   Nothing reaches the box without it.
2. **relayadmin checks Access's JWT** (`Cf-Access-Jwt-Assertion`) on every
   request: signature against the team's published keys, `aud`, expiry and
   the allowed email. A request that bypassed Cloudflare gets `403`.
3. **relayadmin's own passkey** (WebAuthn, RP id `admin.relaymsg.app`,
   separate from the app's `relaymsg.app` passkeys). There's no sign-up
   page: a passkey is enrolled with `relayadmin enroll` over SSH, which
   prints a one-time link valid for 10 minutes. Two hardware keys are
   enrolled (one kept offline as a spare).

Sessions:

- Cookie `__Host-relayadmin`, `Secure`, `HttpOnly`, `SameSite=Strict`, random
  256-bit id. Kept in memory only, hashed: a restart signs everyone out.
  15 minutes idle (the page's own 30-second refresh doesn't count), 8 hours
  at most. A session only works with the Access identity that made it.
- **Every action that changes something needs a fresh passkey tap**, even
  inside a session (stage 3).
- Every POST must carry the panel's `Origin`; forms also carry a CSRF token.
- Strict CSP (`default-src 'self'`, no inline script), `frame-ancestors
  'none'`, `Referrer-Policy: no-referrer`, no caching of pages.
- Five failed passkey attempts lock sign-in for 15 minutes and are written to
  the audit log.

Kill switch: `systemctl stop relayadmin`, or removing the Access application,
turns the panel off without touching relayd.

## Audit log

Every sign-in, failed sign-in, report opened and action taken is written to
`admin_audit (id, at, actor, action, target, detail, prev_hash, hash)`.

- `relayadmin` has `INSERT` and `SELECT` only: no `UPDATE`, `DELETE` or
  `TRUNCATE`.
- Each row's `hash` covers the row and `prev_hash`, so a removed or edited
  row breaks the chain. `relayadmin verify-audit` checks it.
- The newest hash is copied into the nightly off-box backup, so the chain
  can't be rewritten from the box alone.
- Kept for 2 years; not swept with the other tables.

## Stages

Built one at a time, with a check-in after each (as with the app).

### Stage 1: sign-in and health (read-only) — deployed

The skeleton: tunnel, Access, JWT check, passkey sign-in, sessions, audit log.
One page, refreshed every 30 seconds:

- **Relay:** relayd up, version, uptime; connected WebSockets; queued
  envelopes and the oldest one's age; database size.
- **Storage:** attachment storage against `-attachment-disk-cap`; historyd
  `GET /health` (free and used bytes).
- **Calls:** TURN failover state (our coturn or Cloudflare) and the reason;
  `turnload`'s month-to-date transfer against the allowance.
- **Phone verification:** Twilio codes sent today against the cap of 30.
- **Accounts:** totals and new per day for 30 days. Counts only, never a list
  of users.

Live numbers (sockets, failover state) need a way to ask relayd. relayd
gains a read-only `GET /status` on a **Unix socket** (`-admin-socket`, mode
0660, group `relayadmin`), never on its HTTP listener. The page also shows
the newest 20 audit entries and whether the chain is intact.

### Stage 2: abuse reports (read-only) — deployed

- A queue of reports, newest first: reason, when, and how many reports the
  reported account has had in 30 days. Accounts appear as their current
  username plus the first 8 characters of the account id.
- Opening a report shows `details` and the forwarded `messages`. These are
  plaintext a user chose to send, so they're behind a click, and each view
  is audit-logged.
- Marking a report reviewed or dismissed needs a new `status` column on
  `reports` (and a migration). The 180-day retention is unchanged.
- As built: the list reads the `admin_reports` view, which has no text
  columns; the content comes from `admin_report_content` only after the
  view is written to the audit log. The panel's role can write
  `reports.status` and nothing else in `reports`, and a CHECK constraint
  limits it to `open`, `reviewed` and `dismissed`.

### Stage 3: actions

Each action needs a fresh passkey tap (not just the session), a typed
reason, and goes into the audit log before it runs. relayadmin doesn't write
accounts itself: it asks relayd over the admin socket (new `POST` routes
there), so the existing delete logic, socket closing and broadcasts are
reused and the panel's database role still can't touch `accounts`.

Built in three parts, with a check-in after each: **3a** suspend and delete
(relayd and panel), **3b** bans that survive a reinstall, **3c** the app's
screens.

#### 3a: suspend, unsuspend, delete — built

- **Suspend / unsuspend.** New `accounts.suspended_at`. While suspended,
  relayd answers authenticated requests and the WebSocket upgrade with
  `403 {"error": "account suspended"}`, closes the account's sockets, and
  won't mint sender certificates, send tokens, invites or TURN credentials.
  Envelopes to the account still queue (it may be unsuspended).
  **Limitation:** sealed sends carry no sender identity, so a sender
  certificate the account already holds keeps working until it expires (7
  days). Recipients can still block it.
- **Delete.** The same path as `DELETE /v1/accounts/me`. The username enters
  the usual 7-day cooldown. Reports against the account are kept (180 days).
- **Release a reserved or squatted username**, if it comes up (not built).
- As built: actions are offered only on a report, against its reported
  account, so even a hijacked panel can't pick an arbitrary account. The
  passkey tap is bound to one action, report and session and can't be
  replayed. A suspended account can still delete itself (with any step-up)
  and sign a device out; everything else gets `403 "account suspended"`.

#### 3b: bans that survive deleting the app — relay side built

"Delete and ban" deletes the account and stops the same iPhone, phone
number, email or Apple/Google sign-in from making a new one. Deleting and
reinstalling Relay doesn't get around it; a different iPhone *and* new
identifiers do.

- **The iPhone: Apple DeviceCheck.** Apple keeps two bits per physical
  device for our developer team; they stay set until we reset them, through
  app deletion and erasing the phone. bit0 = banned; bit1 unused.
  - The app attaches a fresh DeviceCheck token (`Relay-Device-Check`
    header) to every request that creates an account, signs in or links a
    device, and sends one at most daily on an authenticated request so the
    relay holds a token under a day old for each device (`devices`
    column, overwritten each time; tokens are ephemeral and identify
    nothing to us).
  - On ban, relayd sets bit0 for every device of the account that has a
    stored token. A device without one (offline for a day) is marked on its
    next request: the account is suspended first and deleted only once
    every device is marked, or when the admin chooses "delete now".
  - Every sign-up, sign-in and device-link path asks Apple for the bits;
    bit0 → `403 {"error": "device not allowed"}`.
  - Requests without a token (older builds, scripts) are accepted until
    `-require-device-check` is turned on, once every build in use sends one.
  - If Apple's service doesn't answer, relayd lets the request through and
    logs it (an outage there shouldn't stop every sign-up).
  - **Block devices (built 2026-12-18):** a report page lists the
    reported account's devices (number, added, last Apple token, state);
    ticked ones are blocked and marked with Apple, behind a reason and a
    passkey tap, and the account is left alone.
  - **Panel layout (2026-12-18):** a report page shows the report and its
    content on the left with the account's devices (Block / Unblock per
    device), and the account's state and actions on the right; every
    action opens one dialog that says what it does and asks for a reason,
    then the passkey. The nav shows open reports and appeals as badges.
  - **Unban (built 2026-12-18):** the app's "can't use Relay" screen has
    a "Request a Review" button that sends a fresh token and a message; the
    phone keeps a secret in its Keychain to check back. The panel's
    **Appeals** tab lists them (message, when asked, the month Apple marked
    the phone; never which account was banned, which Relay no longer
    knows). Unblock and Decline each need a reason and a passkey tap,
    audited first like the account actions. Unblocking clears bit0 at once
    if the stored token still works, or when the phone next checks.
    Unblocking a phone doesn't lift the old account's identifier bans.
  - As built: the "ban" action goes through relayd's admin socket like the
    others. Identifier bans are enforced by a trigger on `accounts`, so
    every write that sets an email, phone, identity link or Supabase id is
    covered. A device that never sent a token can't be marked; "Delete now"
    ends the wait.
- **Identifiers.** On ban, the account's phone-number token, email token
  and Apple/Google subject are copied to `banned_identifiers` (the same
  keyed hashes the relay already stores, never the number or address).
  Sign-up, adding a number or email, and OAuth sign-in reject a banned one.
- **Needs:** an Apple key with DeviceCheck enabled (Certificates, IDs &
  Profiles → Keys), stored on the API box like the APNs key. The privacy
  policy says banned devices are marked with Apple's DeviceCheck.

#### 3c: the app

"This account has been suspended" and "This iPhone can't use Relay"
screens, the DeviceCheck header, and the daily token refresh.

Not planned: anything in "What it must never be able to do".

### Talking to reporters — built

Each report has a **Reporter and contact** section:

- **Updates**: *We're looking into it*, *We've taken action* or *No action
  taken* go to the reporter's Relay ✓ chat (the Relay Team's end-to-end
  encrypted chat) as a `ReportUpdate`: only the status, the report's ref (first
  8 hex digits of its id) and the reported username. Audited
  (`reporter_updated`) before relayd is asked; the last one sent shows on the
  report. Anonymous reports have nobody to tell, and the app's anonymous
  toggle says so.
- **Message reporter / Message reported account**: the panel can't write into
  an end-to-end encrypted chat, so it shows a `relay://add/<username>` link and
  its QR code, to open with the Relay app signed in as the Relay Team (@relay).
  Each one shown is audited (`conversation_opened`).
- While a reporter's child safety or terrorism report is open (until an
  actioned / no-action update, or 30 days), their app sends no photos or files
  to the Relay Team chat (voice messages still go), so material isn't sent to
  the team. That's enforced in the reporter's app, as the relay can't see what
  a message holds.

### Referrals to authorities — built

Australia's online safety standard (RES, s 16) asks Relay to tell police
about a serious and immediate threat to someone's life, to notify an
organisation that verifies child abuse material when a report shows new
material, and to notify one for pro-terror material. Each report has an
Authorities section:

- **Danger to life**: who to call (000, Police Assistance 131 444, police
  abroad, NCMEC for a child outside Australia) and what to tell them.
- **Refer to authorities**: where to send the report, by reason (NCMEC
  CyberTipline, which reaches police worldwide, and ACCCE for child safety;
  Tech Against Terrorism and the National Security Hotline for terrorism;
  eSafety and police for anything).
- **What to give them**: the report's id, reason, time and reported account,
  and, once the content has been opened (logged), the forwarded messages and
  each file's type, size and SHA-256. Relay never has the files of child
  safety or terrorism reports, so it never sends material, only fingerprints.

The admin reports by phone or on the agency's own form, then records it. The
record is an audit entry (`report_referred` / `danger_to_life_reported`), so
it's hash-chained and outlasts the report's 180 days (s 39 asks for two
years). Recording needs only the signed-in session, not a passkey tap: it
changes nothing about any user. Later: sending to NCMEC's reporting API once
Relay is registered, and matching fingerprints against NCMEC's hash list.

### Child safety and terrorism: phones blocked — built

On a child-safety or terrorism report, **Suspend** also blocks the account's
iPhones and iPads (marked with Apple, or refused until they can be), so the
person can't start a new account while the report is looked into. Its audit
entry is followed by the block's result. Unsuspending leaves the devices
blocked: if the report was wrong, use Unblock devices too. Plain **Delete**
isn't offered on these reports, since it would let the same phone, email and
number sign up again; **Ban** is (it already marks every device and blocks
the email, number and sign-in). "Delete now" on a ban under way still works.
Usernames that sexualise children or promote terrorism are refused at sign-up
and rename (server/README.md, *Blocked usernames*).

### Mail — built

**Mail** (top bar, with a count of open mail) is the inbox for every
relaymsg.app address. Resend receives the mail (the domain's MX points at
it); relayd pulls it every minute with the Resend key it already holds and
keeps a plain-text copy; relayadmin reads it from the database (read, and
change status only) and asks relayd over the admin socket to send replies,
so the panel still holds no keys.

- Mailboxes: Safety, Abuse, Security (flagged red), Legal, Privacy, Support,
  Hello, and Other for any other address. Each has Open, Done and Spam.
- A message shows From, To, Cc, Reply-To and the SPF/DKIM/DMARC results:
  **Unverified sender** when the sender's domain didn't vouch for it,
  **Failed DMARC** (likely forged) when it says it didn't send it. Mail to
  safety@ carries a warning about abuse material.
- Bodies are plain text only: email HTML is never rendered, links aren't
  clickable, and remote images never load (so no tracking pixels).
- Attachments stay with Resend. Opening one fetches a one-hour link through
  relayd, opens it in a new tab, and writes `mail_file_opened` to the audit
  log first.
- **Reply** sends plain text from the address the mail was sent to (as
  "Relay Support", "Relay Safety", …) with the original quoted and proper
  threading headers; the sent reply is stored and shown in **Everything
  with** the sender. `mail_replied` is written first (no entry, no reply);
  a failed send is logged as `mail_reply_failed` and keeps the draft.
- Status changes (`mail_status`) are audited too. Session and CSRF only, no
  passkey tap, like the fingerprint list.
- Copies are deleted after two years. **Check now** pulls straight away.

Resend's own Inboxes viewer isn't needed (it's paid past three); receiving
itself is free and covers every address.

### Fingerprint matching — built

The reporter's phone sends three fingerprints with each reported file:
SHA-256 and MD5 of the file (both match only the identical file; MD5 is what
NCMEC's and other lists use alongside SHA-256) and, for a photo, Meta's PDQ
perceptual hash, which still matches after resizing, recompression or a
brightness change (measured: 6–10 bits apart against a 31-bit threshold;
different photos 120+ apart). PDQ doesn't survive cropping beyond about 1%, or
mirroring; PhotoDNA does better there but is licensed, not open.

**Fingerprints** (top bar) is the list: add one (type, hash, what it is:
child abuse material, terrorist material, or a harmless test entry; source;
note), import up to 10,000 at a time (a hash per line, or `kind,hash`; any bad
line stops the whole import), and remove one with a reason. On a report, after
Show content, each file shows its fingerprints and an **Add to known list**
button, so confirmed material from one report catches it again in the next.
Each change is written to the audit log first (`fingerprint_added`,
`fingerprints_imported`, `fingerprint_removed`); no entry, no change. It needs
the signed-in session, not a passkey tap: an entry changes nothing about an
account, it only flags reports.

A match marks the report **Known match**, puts it first in the queue, opens
the danger and referral sections, and lists which file matched which entry
(and for PDQ how many bits apart) under **Matches**. The referral summary
carries all three fingerprints. Matching is a database view, so entries
added later flag earlier reports too.

To test it with a harmless photo: send yourself a flower, report the chat as
Child safety, open the report's content, press **Add PDQ** with "Test
(harmless)", and the report shows Known match. Remove the entry afterwards.

Later: NCMEC's and Tech Against Terrorism's lists once Relay has access
(import, or a scheduled fetch), and a faster PDQ index once the list is large
(the view compares every entry, fine for thousands, not millions).

## Database

`server/deploy/relayadmin.sql` creates the `relayadmin` role (peer auth, no
password) and grants:

| Object | Grants |
|---|---|
| `admin_totals`, `admin_signups_by_day` (views) | `SELECT`. Counts only. |
| `admin_audit` | `SELECT, INSERT` (append-only). |
| `admin_passkeys` | `SELECT, INSERT, UPDATE` (UPDATE for the signature counter and last use). |
| `admin_enroll_tokens` | `SELECT, INSERT, DELETE` (DELETE spends a link). |
| everything else | nothing |

The views run with relayd's rights, so the panel gets aggregates without
`SELECT` on `accounts`. Stage 2 adds `SELECT` on the `admin_reports` and
`admin_report_content` views, and `SELECT (id, status)` / `UPDATE (status)`
on `reports`. Stage 3 actions go through relayd, so `relayadmin` never gets
write access to `accounts`.

## Deploying stage 1

1. **Cloudflare Zero Trust** (dashboard): create a tunnel and install its
   `cloudflared` connector on the API box as a service. Add a public hostname
   `admin.relaymsg.app` → `http://127.0.0.1:8090`. Then an Access
   application for `admin.relaymsg.app` with one Allow policy: your email,
   requiring a security-key login. Note the team name and the
   application's AUD tag.
2. **relayd**: deploy the new build with `-admin-socket
   /run/relay/admin.sock -admin-socket-group relayadmin`, and
   `RuntimeDirectory=relay` / `RuntimeDirectoryMode=0755` in its unit. It
   creates the admin tables on start.
3. **relayadmin**: `useradd --system --no-create-home --shell /usr/sbin/nologin
   relayadmin`; copy the binary to `/usr/local/bin/relayadmin`; run
   `relayadmin.sql` as postgres; write `/etc/relay/relayadmin.env`
   (`ACCESS_TEAM`, `ACCESS_AUD`, `ACCESS_EMAILS`, root-owned, 0640 group
   relayadmin); install `relayadmin.service` and start it.
4. **Passkeys**: `sudo -u relayadmin relayadmin enroll -email <you> -name
   "YubiKey (main)"`, open the link, tap the key. Repeat for the spare.
5. Check: from a browser that isn't signed in to Access you get Cloudflare's
   login, never the panel; `curl` to the origin IP gets nothing (no port).

## Open questions

1. Does Morgan get access? If yes: a second Access identity, their own
   passkeys, and probably a read-only role until stage 3 is settled.
2. Which identity provider backs Access (and so enforces the security-key
   requirement)?
3. ~~Should a suspension be visible to the account's contacts?~~ Only to the
   suspended user, for now: messages to it still queue, and contacts see
   nothing different.
