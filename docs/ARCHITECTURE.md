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

Each side of a conversation writes to a Veilid DHT record of its own:

| Side | Who | Record | Subkeys |
|---|---|---|---|
| 0 | inviter | created with the invite | 0–127, and 128 for the invitee's announcement |
| 1 | invitee | created on accepting | 0–127 |

In each record the first subkey is a header (next sequence number, the
writer's current private route, the writer's identity public key, the
identity it takes for the other side's, and the keys described under *Keys*).
The other 127 subkeys are a ring holding the most recent messages. The header
is signed with the identity key over a fixed text (`kast-h4|…`) that names
the conversation and the side, with a count that only grows.

Conversations started with an earlier version are shown and no longer used.
Some code for their layout, one record with two writers, is still there.

Veilid limits each value to 1 MiB divided by the record's subkey count, so the
count trades history for message length: 128 per side allows about 2,800 bytes
of text per message. 256 per side was tried and rejected, because the header
then no longer fits whenever the route in it is large. A header may take
about 8,000 bytes, all that a value of the record holds: a route needs about
2,300 of them, and the keys up to 3,400. The count travels in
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

**Groups.** A group has no shared record. Every member owns a record of 128
subkeys, which only they can write, and reads those of the others:

| Subkeys | Content |
| --- | --- |
| 0 | the header |
| 1 | the *offer*: one-time public keys `{"k": X25519, "m": ML-KEM-768}` |
| 2 to 9 | *boxes*: the member's keys, sealed for each of the others |
| 10 to 13 | the list of members, sealed |
| 14 to 127 | the ring of messages; extra pages as in a conversation |

A member has an Ed25519 key pair for the group. Their *tag*, the first 16 hex
digits of the SHA-256 of `kast-member|<public key>`, names them everywhere,
through every change of record. Group messages travel through the DHT only,
without the direct route.

An invitation is a control message over the one-to-one conversation with a
contact: `{"t":"invite","gid","name","creator","by","head","slots"}`, with the
public keys of the creator and of the inviter, and the inviter's record. It is
kept there until the user answers. On Join the contact's app makes its key
pair and record, publishes its offer, and replies `{"t":"join","gid","head",
"i"}`. Declining sends nothing. The inviter's app then signs the statement
that adds them and seals keys to their offer. An inviter who changed records
meanwhile sends the invitation again; from someone who has joined already it
is taken as word of the new record.

The header is `{"b": <JSON as text>, "s": <signature>}`, signed over
`kast-g3|head|<group id>|<record key without its encryption key>|<b>`:

| Field | Meaning |
| --- | --- |
| `v`, `c` | 4, and a count that only grows |
| `next`, `main`, `pages`, `first` | as in a conversation; `first` is where this record begins |
| `acks`, `got` | by tag: how far the writer has read, and the newest epoch they were given |
| `e`, `o` | the writer's epoch, and the name of their offer |
| `k` | the boxes: how many subkeys, and their SHA-256 |
| `x` | sealed for members: `l` the list (subkeys and SHA-256), `d` a digest of its content, `to` the next record |
| `left`, `over`, `gone` | the writer left; goes on elsewhere; without whom |

**Group keys** (`app/lib/group_keys.dart`, `src/group_keys.rs`; both are tested
against the same digest). Each member begins *epochs* of their own, named by
the time in milliseconds and always rising: a chain key and a header key, both
random. The chain moves on as in the one-to-one ratchet. A message is stored
as `{"gk":3,"e","n","c"}` with the associated data
`kast-g3|msg|<group id>|<tag>|<epoch>|<number>`. The header key seals `x` and
the list.

A box holds the chain as it stands, the header key and the number of the next
message. Boxes to one offer form a parcel: `o` the offer, `c` an ML-KEM
ciphertext, `l` its name, and `b` the boxes. The ML-KEM secret starts a chain
of its own, one step per box, and each step is combined with an X25519
agreement between a new key pair of the writer and the offer. Readers confirm
with `got`, after which the box is dropped. Whoever's header lacks the present
epoch, with no box waiting for them, is given one again, which is all it takes
after a restored backup. A message whose keys have not arrived is left unread
until they do.

An epoch is replaced once it is used and a day old, and an offer once it is
used and an hour old. The profile is saved with the keys moved on before
anything leaves the device.

**The list of members** (`app/lib/group_roster.dart`, `src/group_roster.rs`) is
a set of signed statements `{"a","t","c","i","h","m","u","n","s"}` over
`kast-g3|say|<group id>|a|c|t|i|h|m|u|n`, of the kinds `add`, `remove`, `admin`
and `demote`. Everyone keeps and passes on all of them, with `at`: where each
member writes, as far as they know. Of each author the last statement about
each member counts. Only the creator's `admin` and `demote` count. A `demote`
says up to which of that admin's own statements theirs still hold. Lists are
exchanged only when the digests differ.

**Leaving and removal.** A device that learns that somebody is gone begins a new
epoch without them, makes a new record, and closes the old one with a header
that says `over`, `gone` and, sealed, `to`. The new record is saved in the
profile before the old one names it, so an interrupted move is finished later.
Readers follow once the old record is read to its end, or after ten minutes. A
reader who lacks the keys to see `to` uses `at` from another member. The
details and what this does and does not protect are in
[SECURITY.md](../SECURITY.md#removing-a-member-and-leaving).

**Invites.** The invite code is base64url JSON: `v` (3), `id`, `k` (the
inviter's record key, which includes the record's encryption key), `hw` (a
key pair that writes subkey `n` of that record and nothing else), `n`
(subkeys per side), `s` (a 32-byte secret) and `i` (the inviter's identity
public key). The invitee creates its record, writes its header there, and
then writes an announcement to subkey `n` of the inviter's record: its
identity public key, its record key encrypted with a key agreed between the
two identity keys, a BLAKE3 hash of `s` followed by the text
`kast-hello1|id|identity|record`, and its identity key's signature over
that text. The inviter takes the first announcement that checks out, and
from then on names that identity in its own header (`p`). An invitee who
finds another identity named there knows the code was used by someone else.
Whoever holds the code first can join, so it must be sent over a channel you
trust. Codes of earlier versions are refused.

**Identities.** Each side generates its own identity keypair on its own device
and publishes the public half in its header. The peer's identity is pinned the
first time it is seen. Every message is signed with the sender's identity and
encrypted with a key of its own (see *Keys*). A party who only
intercepted the invite code therefore cannot read messages, and neither side can
forge the other's. Both clients show a safety code; if the two people see the
same code, nobody used an intercepted invite to sit between them. A holder
of a used invite code can write only the announcement subkey, which is no
longer read.

**Keys.** One-to-one messages are sealed with a Double Ratchet
(`app/lib/ratchet.dart`, `src/ratchet.rs`; both are tested against the same
digest). Three header fields set up its sessions:

| Field | Holds |
|---|---|
| `se` | the *epoch* of the session the writer sends in; 0 for none |
| `so` | the writer's offer: `k`, an X25519 key, and `m`, an ML-KEM-768 key, both for one use |
| `sa` | the writer's answer, if it started the session: `e` its epoch, `o` the offered key it answers, `k` a one-time key, `r` the first ratchet key, `c` the ML-KEM ciphertext |

An epoch is the time in milliseconds, or one more than the highest epoch
known. On reading the other's header, each side goes by three rules:

1. An answer of ours that they have followed (their `se` has reached it) is
   taken out of our header.
2. If their answer is to the offer we show and its epoch is above ours, we
   follow it and make a new offer. Of two with the same epoch, the inviter's
   counts.
3. If we have no session, or our answer is to an offer they no longer show,
   we start one from the offer they show now.

So accepting an invite, restoring a backup on either side or on both, and
`kast renew` are the same exchange. A session that was replaced is kept for
messages still on their way, at most two of them.

A message is stored as `{"e","k","f","q","n","s","b"}`: epoch, ratchet key,
the number of the first message under that ratchet key, its own number,
nonce, signature and ciphertext. A message's place in its chain is `q - f`,
so the ratchet needs no counter of its own. The signature covers
`kast-r1|sent|<conversation>|<side>|e|k|f|q|n|b`, and the associated data is
`kast-r1|msg|<conversation>|<side>|e|k|f|q`. The profile is saved with the
chain moved on before a message leaves the device, so a crash skips a key and
never uses one twice.

**Delivery.** Two paths run side by side, and the receiver removes duplicates by
sequence number:

- *route*: an app call over the peer's private route. Fast, with an
  acknowledgement, but both peers must be online.
- *dht*: the message is written to the sender's side of the record. The peer
  reads it whenever it is next online.

**Replies and reactions.** Both name an earlier message by its number and
its writer: `{"s": <number>, "a": <writer>}`, where the writer is the side of
the record (0 or 1) in a conversation, and in a group the writer's tag (see
Groups above). A reply is an ordinary message that carries this as `re`.
A reaction is a message with empty text that carries it as `rx`, with `e`:
the emoji, or an empty string to take the reaction back. Each person has one
reaction per message, so a new one replaces the last. With extra encryption,
`re` and `rx` travel inside it beside the text, and a reaction that arrives
outside it is ignored. Nothing of the quoted message is sent: each app shows
its own copy, and says so when it has none.

## What is taken from others

Everything a peer writes is JSON that may say anything, and is checked before
it is used; the app does this in one place, `app/lib/wire.dart`, and the Linux
client holds comparable limits.

| What | Limit in the app |
| --- | --- |
| A value read as JSON | 64 KiB |
| A message number | 1 to 2^40 (the Linux client: up to 2^53-1) |
| A header's confirmation | no more than was sent, or the header is not used |
| Keys skipped ahead in a chain / kept for messages that have not come | 100,000 / 2,000 |
| Extra pages in a header | 16, each a record key, none one of our own |
| Numbers kept one by one ahead of a gap | 4096 |
| Subkeys a side of a conversation / of a group record | 2 to 512 / 16 to 1024 (the Linux client: up to 512) |
| Members in a group's list | 256 |
| Statements about a group's members / epochs kept of one writer / boxes waiting for one reader | 512 / 64 / 16 |
| Invitations waiting from one contact | 8 |
| Text of a message | 32768 UTF-16 units |
| Names / member names / file names | 60 / 40 / 100 characters, one line, without hidden or direction-changing characters |
| Picture or file / profile picture | 8 MiB / 250,000 bytes |
| Picture shown | 8192 pixels a side and 2^24 in all; a profile picture 1024 and 2^20 |
| A reaction | one emoji |

A time stated more than ten minutes ahead of the phone's clock is replaced by
the phone's.

## Pictures, files and relays

A picture or file is encrypted with a fresh random key (Veilid's
XChaCha20-Poly1305) before it leaves the device; the key and nonce travel in
an ordinary Kast message. A blob that was altered fails to decrypt.

By default the encrypted blob goes through Veilid itself: it is cut into
values of 32 KB in DHT records of its own, 32 values (about 1 MB) to a record,
and the message carries the records' keys. The limit is 8 MiB. This needs no
server, but it is slow and uses a lot of data.

Two contacts can make this faster by sharing a channel on a **relay**: a
small server that one of them runs or trusts.

```
read -rs KAST_RELAY_SETUP_KEY; export KAST_RELAY_SETUP_KEY    # type a secret of yours
cargo run --release -p kast-relay -- --listen 0.0.0.0:8787 --dir kast-relay-data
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

A request with a body must give its `Content-Length`; one with
`Transfer-Encoding` is refused. The limits on requests and connections are in
[RELAY.md](RELAY.md#limits).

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

In the app, the relay offered is the owner's personal relay (below), and an
offer is answered or stopped from the contact's details → **Relay**. The
offer is the message `{"r": {"t": "offer", "u": <address>, "s": <secret>,
"h": 1}}`, answered with `accept` or `decline` and ended with `off`; `h`
marks a personal relay. The Linux client can propose any relay. A picture is scaled to at most 1600 pixels a side
before sending. A received picture is fetched automatically from the DHT or
from the relay both sides agreed on. A message from before relays may give an
`http://` or `https://` address for its picture or file; neither client fetches
it.
A tap on a picture opens it full screen, where it can be zoomed and saved to
the phone's gallery under Pictures/Kast.

## Personal relays

Someone can move their phone's whole connection to a relay. The relay runs
a Veilid node, and the app sends it each
operation it would have given its own Veilid library, as JSON over HTTPS,
and listens on a WebSocket for what the network sends back:

| Request | Meaning |
| --- | --- |
| `PUT /a/<account>` | open an account, named like a channel by the SHA-256 of a secret; needs the setup key |
| `POST /a/<account>/node` with `{"op": ...}` | one operation: `open`, `create`, `get`, `set`, `watch`, `flush`, `close`, `delete`, `route_new`, `route_import`, `route_release`, `call`, `reply`, `state` |
| `GET /a/<account>/node/down?beat=<seconds>` | WebSocket of text frames: `hello`, then updates as `{"ev": <Veilid update>}`, and `{"hb":1}` when idle |
| `ANY /a/<account>/via/<base64url of https://host:port>/c/...` | the same request, made by the relay to another relay's channel, with `X-Kast-Auth` as its `Authorization` |

Arguments and results are the JSON forms of Veilid's own types, the ones
its Flutter plugin exchanges with the library, so in the app the relay
stands in for Veilid's routing context without the protocol code knowing
(`relay_net.dart`). Keys are still generated and everything is still sealed
on the phone, with a Veilid library that is started but never attached.

`hello` carries `boot` (new each time the node starts), the routes of this
account that are still alive, and `dirty`: the records that changed while
the phone was not listening. A phone that sees the `boot` it knew reads only
those; otherwise it opens everything again. While no phone listens, the node
answers a call over the account's route with `held`.

Nothing in the conversation protocol changes: a contact cannot tell a relay
from a phone except by the `held` answer. A client may ask over a route
whether the phone is there with `{"c": <conversation>, "ping": 1}`, which a
phone answers `ok` and ignores.

Two people who both have a relay still share one channel, on the relay of
whoever sent the invite if both offer at once. Each reaches it through their
own relay (`via`), so a picture or a call travels phone → relay → relay →
phone.

## Relays through Tor

The Android app links the Tor client (`info.guardianproject:tor-android`),
which runs as a thread of the app's own process and takes SOCKS5
connections on a port of the phone. `Tor.kt` starts and stops it and asks
it how far it has come; `tor.dart` starts it the first time a connection
needs it, and makes connections through it in the form Dart's HTTP client
and WebSockets take (`HttpClient.connectionFactory`). Tor is given the host
name, never an address looked up on the phone.

A connection goes through Tor if the host ends in `.onion`, or if the
setting `relays_over_tor` is on. That covers every request to a relay: an
account's operations and its listening WebSocket, a channel's blobs, and a
call's two WebSockets. An `.onion` address typed without a scheme is taken
as `http://`.

What goes through Tor goes straight from the phone, also for someone with
a personal relay: a contact's relay reached through Tor is not reached
`via` their own, since Tor already hides the phone. A relay therefore never
needs Tor to reach another, and answers 502 when asked to pass something on
to an `.onion` address.

A relay started with `--onion` is a hidden service by itself
(`relay/src/onion.rs`): it runs Arti on two threads of its own, launches a
service whose key Arti keeps under `<dir>/tor`, and copies each stream that
arrives for port 80 to the port the relay listens on, so the relay's HTTP
server serves it like any local connection. Without `--listen` that port
is one of `127.0.0.1` chosen by the system, so the hidden service is the
only way in from outside the machine. That Tor is used for nothing
else. The Linux client reaches a hidden service through the SOCKS port
named in `KAST_TOR`.
