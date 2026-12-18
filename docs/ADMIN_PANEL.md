# Admin panel: design

Status: stages 1 and 2 deployed 2026-12-18. Nothing here changes the wire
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
attacker reads aggregate stats and abuse reports, and suspends or deletes
accounts until it's noticed. It can't read anyone's messages or impersonate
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

Each one needs a passkey tap, a typed reason, and goes into the audit log.
relayadmin doesn't write these itself: it calls relayd on the admin socket,
so the existing delete logic, socket closing and broadcasts are reused.

- **Suspend / unsuspend an account.** New `accounts.suspended_at` column.
  While suspended, relayd answers authenticated requests and the WebSocket
  upgrade with `403 "account suspended"`, closes its sockets, and won't mint
  sender certificates, invites or TURN credentials. The app needs a
  "This account has been suspended" screen (app work, its own stage).
  **Limitation:** sealed sends carry no sender identity, so a sender
  certificate the account already holds keeps working until it expires (7
  days). Recipients can still block it. Cutting that off sooner would mean
  certificate revocation, which is a separate design.
- **Delete an account.** Runs the same path as `DELETE /v1/accounts/me`.
  The username enters the usual 7-day cooldown.
- **Release a reserved or squatted username**, if it comes up.

Not planned: anything in "What it must never be able to do".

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
3. Should a suspension be visible to the account's contacts, or only to the
   suspended user?
