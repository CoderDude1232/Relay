# Bluetooth messaging and bridging

What Relay does when a phone has no signal and other phones running Relay are
close by:

1. **Direct.** Two people who chat text each other phone to phone.
2. **Bridge.** A phone with a connection passes a cut-off phone's encrypted
   requests to the relay and brings the answers back.

Both work only while Relay is **on screen on both phones**. There is no
Bluetooth background mode. Both are on by default (Profile → Privacy → Bluetooth
Messaging, Help Nearby Phones), after iOS's own permission prompt. The server
needed no changes.

## Pieces

| Where | What |
| --- | --- |
| `RelayKit/Nearby/ServerReachability` | Whether the relay really answers. Reusable by anything that picks a route |
| `RelayKit/Nearby/NearbyRadio` | The radio as a protocol, so another transport can replace Bluetooth |
| `RelayKit/Nearby/NearbyCrypto`, `NearbyLink` | The encrypted link |
| `RelayKit/Nearby/NearbyEngine` | When to look, which links to keep |
| `RelayKit/Nearby/BridgeLimits`, `TunnelDetour` | What a helper carries; sending the tunnel's requests another way |
| `SecureStorage/DeliveryQueue` | The saved outbox |
| `Relay/Nearby/` | Core Bluetooth, the app side, the UI |

## When

- A phone is **cut off** after 2 seconds with no network, or when the relay
  doesn't answer a check within 10 seconds, whatever iOS says about the network.
  It's back once the relay has answered twice, at least 10 seconds apart.
- A cut-off phone advertises one fixed service id, nothing else, and scans. A
  phone with a connection scans 5 seconds in every 20, or all the time while a
  chat with an undelivered text is open.
- At most 4 links. A phone with nothing to offer is left alone for 3 minutes.

## The link

Fresh X25519 keys on every connection, HKDF-SHA256, ChaCha20-Poly1305 with
counters. A listener sees sizes and timing only.

Contacts recognise each other by tags: an HMAC over this connection's keys,
under a secret both derive from their identity keys. The connecting phone always
sends 256 tags, padded with random bytes, so a stranger learns neither who it is
nor how many chats it has. Once a contact is recognised, the keys are mixed with
the shared secret, which shuts out a phone in the middle.

Left out, and treated like strangers: blocked people, message requests, a safety
number change that hasn't been accepted, and chats hidden by Panic Mode. Relay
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

## Bridge

Every request Relay makes is already sealed to the relay's tunnel key
([TUNNEL.md](TUNNEL.md)). When a phone is cut off, that sealed request goes over
Bluetooth to the helper, which posts it unchanged and returns the sealed answer.

| | Learns |
| --- | --- |
| Helper | That a nearby phone is using Relay; the size and time of its requests. Not who, to whom, or what |
| Relay | What it always does, but with the **helper's IP address** |
| Cut-off phone | That a nearby phone helped. Not whose, unless they're contacts |

A helper can hold back or delay a request, like any network can. It can't change
one: the tunnel rejects that.

Protection for the helper:

- It posts to the relay's tunnel address and nowhere else, so this is no general
  way onto the internet.
- Requests up to 64 KB, answers up to 128 KB. That fits texts, not photos.
- Per phone: 2 at once, a burst of 20 then one every 2 seconds, 2 MB a link.
- Overall: 4 at once, a burst of 40 then one a second, 10 MB a day.
- Paused in Low Data Mode and Low Power Mode. Off with its own switch.

The relay's own limits and one-use send tokens still apply to the cut-off phone,
so a bridge gives a spammer nothing extra.

## Choices worth a second look

- **Anyone on Relay can be helped, not only contacts.** The helper can't tell who
  is asking without that person giving themselves away.
- **Traffic from strangers comes from the helper's IP address.** The relay could
  tag bridged requests so abuse isn't blamed on the helper; it doesn't yet.
- **The daily 10 MB counts against mobile data too.**

## Not known yet

Range, battery use, and behaviour among hundreds of phones (a stadium) need real
devices. The limits above are estimates.
