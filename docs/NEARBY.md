# Bluetooth messaging

Two people who chat can text phone to phone when one of them has no signal and
they're close by.

It works only while Relay is **on screen on both phones**. There is no Bluetooth
background mode. It's on by default (Profile → Privacy → Bluetooth Messaging),
after iOS's own permission prompt. The server needed no changes.

## Pieces

| Where | What |
| --- | --- |
| `RelayKit/Nearby/ServerReachability` | Whether the relay really answers. Reusable by anything that picks a route |
| `RelayKit/Nearby/NearbyRadio` | The radio as a protocol, so another transport can replace Bluetooth |
| `RelayKit/Nearby/NearbyCrypto`, `NearbyLink` | The encrypted link |
| `RelayKit/Nearby/NearbyEngine` | When to look, which links to keep |
| `SecureStorage/DeliveryQueue` | The saved outbox |
| `Relay/Nearby/` | Core Bluetooth, the app side, the UI |

## When

- A phone is **cut off** after 2 seconds with no network, or when the relay
  doesn't answer a check within 10 seconds, whatever iOS says about the network.
  It's back once the relay has answered twice, at least 10 seconds apart.
- A cut-off phone advertises one fixed service id and a random token, new each
  time Relay comes on screen, and scans. When both are cut off, the phone with
  the lower token connects, so there's one connection, not two. A
  phone with a connection scans 5 seconds in every 20, or all the time while a
  chat with an undelivered text is open.
- At most 4 links. A stranger's phone is dropped after the handshake and left
  alone for a minute.

## The link

Fresh X25519 keys on every connection, HKDF-SHA256, ChaCha20-Poly1305 with
counters. A listener sees sizes and timing only.

Contacts recognise each other by tags: an HMAC over this connection's keys,
under a secret both derive from their identity keys. The connecting phone always
sends 256 tags, padded with random bytes, so a stranger learns neither who it is
nor how many chats it has. Once a contact is recognised, the keys are mixed with
the shared secret, which shuts out a phone in the middle.

Left out, and treated like strangers: blocked people, message requests, a safety
number change that hasn't been accepted, and chats hidden by Panic Mode. Changes are
checked with the key directory whenever Relay connects, so most are settled
before the signal goes. Relay
never lists who is nearby.

**This handshake is our own and hasn't been reviewed by anyone outside.** What
it protects is who is talking. Message content doesn't depend on it.

## Direct messages

The envelope is the same as through the relay: the Signal session, sealed sender
and the post-quantum layer. The receiving phone runs it through the same
`EnvelopeProcessor`. The sender's certificate is saved and renewed daily; it
lasts a week, so a phone offline longer than that has to connect once.

- Carried: one-to-one texts, replies, reactions, edits, unsends, receipts.
  Photos, voice messages, groups and calls wait for a connection.
- "Delivered" is shown once the other phone has stored it. No answer in 8
  seconds means it stays queued.
- A text may arrive both ways. The receiver claims each one by a hash of sender
  and time, kept 30 days, and drops the second. Reactions and edits carry a time,
  and an older one never replaces a newer one.
- When a link opens, texts from the last 24 hours that the relay took but the
  other phone never confirmed go again.
- The recipient's other devices, and the sender's own, get their copies from
  the relay later.

## Left out: bridging

A phone with a connection could pass a cut-off phone's sealed requests on to the
relay. That was built and then taken out before release; the code is in commit
`0074e53` of pull request 10.

## Not known yet

Range, battery use, and behaviour among hundreds of phones (a stadium) need real
devices.
