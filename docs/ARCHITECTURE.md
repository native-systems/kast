# How Kast works

This page describes the protocol that the Android app and the Linux client
both speak. For what the protocol protects and where that stops, see
[SECURITY.md](../SECURITY.md).

Kast is built on [Veilid](https://veilid.com), a peer-to-peer network that
offers two things Kast uses: a distributed hash table (DHT) of small records
that anyone can host and only key holders can read or write, and *private
routes*, through which a node can be reached without revealing its address.
There is no Kast server.

## Conversations

Each conversation is one Veilid DHT record with two writers, created by the
person who sends the invite:

| Side | Who | Subkeys |
|---|---|---|
| 0 | inviter (record owner) | 0–127 |
| 1 | invitee (schema member) | 128–255 |

Within a side, the first subkey is a header (next sequence number, the writer's
current private route, and the writer's identity public key). The other 127
subkeys are a ring holding the most recent messages.

Veilid limits each value to 1 MiB divided by the record's subkey count, so the
count trades history for message length: 128 per side allows about 2,800 bytes
of text per message. 256 per side was tried and rejected, because the header
then no longer fits whenever the route in it is large. The count travels in
the invite; conversations created before it existed keep 32 subkeys per side
(31 messages, 4,096 bytes of text).

**Longer history.** A writer never overwrites messages its reader has not
confirmed. Each header carries a read confirmation (`ack`: everything up to this
sequence number from the other side has been received). When the ring is full
and the reader is behind, the writer continues in an extra single-writer record
of its own, one per page of 127 messages, and lists those records in its header
(`pages`), along with which page the ring itself holds (`main`). Once the reader
confirms a page, its record is dropped, and when the reader has caught up
completely the ring is used again. At most eight extra records are kept per
side, about 1,000 unread messages; beyond that the oldest page is given up and
the reader is told that older messages are no longer available.

**Groups.** A group has no shared record. Every member owns a *head* record laid
out like one side of a conversation (header, ring, extra pages), and reads the
heads of the others. The creator's header carries the member list. An
invitation is a control message sent over the existing one-to-one conversation
with a contact; the contact's app creates its head and replies with its key, and
the creator adds it to the list, where the other members find it. Each header
confirms how far its writer has read every other member, which is what lets
pages be released. Group messages are stored as they are: a head record can only
be written by its owner and only be read by someone who has its key, which
members receive through their encrypted one-to-one conversations. Group
messages travel through the DHT only, without the direct route.

**Leaving and removal.** Whoever was in a group holds the keys of its
records. When the creator removes a member, or sees that one left, the group
moves: the creator makes a new head record, proves the move in the old one
(`moved`, a hash of the new record's key), and sends the new key to each
remaining member over their one-to-one conversation. Each member checks the
proof, makes a new head record and sends its key back; the new header lists
them with a short tag of the record each replaces (`w`). Message numbers carry
on (`first` says where a new record starts), and a member who has not followed
yet is still read from their old record. The details and what this does and
does not protect are in
[SECURITY.md](../SECURITY.md#removing-a-member-and-leaving).

**Invites.** The invite code contains the record key (which includes the
record's encryption key) and the invitee's writer keypair. Whoever holds the
code can join, so it must be sent over a channel you trust.

**Identities.** Each side generates its own identity keypair on its own device
and publishes the public half in its header. The peer's identity is pinned the
first time it is seen. Every message is signed with the sender's identity and
encrypted with a key agreed between the two identities. A party who only
intercepted the invite code therefore cannot read messages, and neither side can
forge the other's. Both clients show a safety code; if the two people see the
same code, nobody used an intercepted invite to sit between them.

**Delivery.** Two paths run side by side, and the receiver removes duplicates by
sequence number:

- *route*: an app call over the peer's private route. Fast, with an
  acknowledgement, but both peers must be online.
- *dht*: the message is written to the sender's side of the record. The peer
  reads it whenever it is next online.

## Pictures, files and private relays

A picture or file is encrypted with a fresh random key (Veilid's
XChaCha20-Poly1305) before it leaves the device; the key and nonce travel in
an ordinary Kast message. A blob that was altered fails to decrypt.

By default the encrypted blob goes through Veilid itself: it is cut into
values of 32 KB in DHT records of its own, 32 values (about 1 MB) to a record,
and the message carries the records' keys. The limit is 8 MiB. This needs no
server, but it is slow and uses a lot of data.

Two contacts can make this faster by sharing a **private relay**: a small
server that one of them runs or trusts.

```
cargo run --release -p kast-relay -- --listen 0.0.0.0:8787 --dir kast-relay-data --setup-key <a secret of yours>
```

One side proposes the relay; the other is asked and must accept before
anything goes through it. Proposing creates a *channel* on the relay, named by
the SHA-256 of a random 32-byte secret. The secret is sent to the contact
inside the encrypted conversation, and every request to the channel must
present it, so only the two of them can leave, fetch or delete blobs there.

| Request | Answer |
|---|---|
| `GET /` | the relay's limits, as JSON |
| `PUT /c/<channel>` | `201`: channel created (needs the setup key if the relay has one) |
| `POST /c/<channel>/b` with the blob as body | `201` and a random 32-character id |
| `GET /c/<channel>/b/<id>` | the blob |
| `DELETE /c/<channel>/b/<id>` | removes a blob |
| `DELETE /c/<channel>` | removes the channel and all it holds |

All `/c/` requests carry `Authorization: Bearer <secret>`.

The relay never sees a picture, a key or a Kast identity. It does see the
network addresses of both sides, the sizes and the times, and it knows that
the two addresses share a channel. It writes no addresses to its log. Messages
never go through it. If the relay cannot be reached, the blob goes over Veilid
instead.

Defaults: blobs up to 8 MiB, kept 30 days, 256 MiB per channel, 4 GiB in all
(`--max-mb`, `--ttl-days`, `--channel-mb`, `--quota-mb`). With `--setup-key`,
only people who know that key can create channels; without it anyone who
reaches the relay can. The relay speaks plain HTTP: put it behind a reverse
proxy for HTTPS, without which a network observer can read the channel secret.

### Voice calls

A call between two contacts who share a relay is set up with messages in the
conversation whose text starts with `kast-call:` followed by JSON; the apps
act on them and do not show them.

| `t` | Sent by | Meaning |
| --- | --- | --- |
| `ring` | caller | a call starts; carries `id` (32 hex digits) and `k`, a 32-byte key in base64 |
| `accept` | callee | answered: both sides connect to the relay |
| `decline`, `busy` | callee | not taken |
| `end` | either | hung up, or given up before an answer |

The sound goes through the relay as WebSocket binary frames. Each side opens
`/c/<channel>/call/<id>/<side>/down` to listen and `.../up` to send; the
relay passes what arrives on one side's `up` to the other side's `down`,
keeps nothing, and drops frames when a listener falls 50 behind. A frame is
the frame's number (8 bytes, big-endian, starting at 1) followed by 20 ms of
Opus sealed with XChaCha20-Poly1305 under `k`, with a nonce made of the
sender's side and that number. The Android app encodes and plays the sound
in Kotlin (`CallAudio.kt`); the Dart side seals, opens and carries the
frames. The Linux client answers a `ring` with `decline`.

In the app, a relay is proposed, answered and stopped from the contact's
details → **Private relay**. A picture is scaled to at most 1600 pixels a side
before sending. A received picture is fetched automatically from the DHT or
from the relay both sides agreed on.
A tap on a picture opens it full screen, where it can be zoomed and saved to
the phone's gallery under Pictures/Kast.
