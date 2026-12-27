# Security of Kast

This document says what Kast protects, with which algorithms, and where the
protection stops. It describes the code in this repository: the Linux client
(`src/main.rs`), the Android app (`app/`) and the optional relay
(`relay/`).

Kast is new. Its protocol has not been reviewed by anyone outside the
project, and neither has Veilid 0.6 as used here. The section
[Known gaps](#known-gaps) lists what separates it from a messenger that
people can rely on for their safety. Read it before trusting Kast with
anything that matters.

## Summary

| Question | Answer |
| --- | --- |
| Who can read a one-to-one message? | The two people in the conversation. |
| Who can read a group message? | The members of the group when it was written. See [Groups](#groups). |
| Is there a server? | Not unless you add one. Messages are stored in Veilid's distributed hash table (DHT) and sent over Veilid routes. You can set up a [personal relay](#personal-relay), a server of yours that joins Veilid in your phone's place and carries pictures, files and calls; none is used otherwise. |
| What can a personal relay read? | Not your messages, pictures, files or calls, with one contact or in a group. It sees who you talk to and when. See [Personal relay](#personal-relay). |
| What does the network see? | Encrypted values, their sizes and the times they change. Not names, not text. See [What others can observe](#what-others-can-observe). |
| Does it resist a future quantum computer? | One-to-one messages recorded today should stay confidential: ML-KEM-768 is part of how their keys are agreed. Signatures do not resist one. See [Keys that change](#keys-that-change). |
| Is past traffic safe if a phone is seized later? | Yes, for messages the phone had read, except what its history still shows. This holds in groups too, with more exceptions. See [Keys that change](#keys-that-change) and [Groups](#groups). |

## What Kast defends against

- **Other users of the network and the nodes that store or relay data.** They
  hold only encrypted values and cannot read or alter messages without being
  noticed.
- **Someone who learns a conversation's record key** but not the
  participants' secret keys. They can fetch the stored values but not decrypt
  the messages, and cannot write to the record.
- **Someone who obtains an invite code after it was used**, for a
  conversation started with this version. The key in the code writes one
  place, where the invitee announced itself, and what is written there is
  no longer read.
- **Someone who recorded a one-to-one conversation and later takes a
  phone.** The keys of messages that were read are gone from it: see
  [Keys that change](#keys-that-change).
- **Someone who swaps keys during the invitation**, if the two people compare
  the safety code.
- **A lost phone that is locked**, to the extent that Android's file
  encryption and Keystore hold: see [On the device](#on-the-device).

It does not defend against malware on a participant's device, against a
participant who shares what they received, or against someone watching the
network closely enough to correlate traffic: see
[What others can observe](#what-others-can-observe).

## Algorithms

Everything in the base protocol uses the primitives of Veilid's `VLD0`
crypto system, called through Veilid's API, except the key derivation and
ML-KEM. Kast implements none of the primitives itself; how they are combined
into a ratchet is Kast's own code, in `app/lib/ratchet.dart` and
`src/ratchet.rs`.

| Purpose | Algorithm |
| --- | --- |
| Signatures | Ed25519 (pre-hashed, with Veilid's signing domain) |
| Key agreement | X25519, on keys converted from the Ed25519 keys; the result is hashed with BLAKE3 and a domain string |
| Message encryption | XChaCha20-Poly1305, 192-bit random nonce |
| Post-quantum key agreement | ML-KEM-768 (FIPS 203), once per session. Linux: RustCrypto `ml-kem`. App: `pqcrypto`, pure Dart |
| Key derivation of the ratchet | HKDF and HMAC with SHA-256. Linux: RustCrypto. App: the Dart team's `crypto` |
| Hashing | BLAKE3 |
| Key from a passphrase | Argon2id, Veilid's default parameters (19 MiB of memory, 2 passes) |
| Random numbers | The operating system's generator, through Veilid |

The second layer adds, when turned on:

| Purpose | Algorithm | Implementation |
| --- | --- | --- |
| Post-quantum key transport | ML-KEM-768 (FIPS 203) | Linux: RustCrypto `ml-kem`. App: `pqcrypto`, pure Dart |
| OpenPGP | Whatever the keys use; keys made in the app are Ed25519 with Curve25519 | Linux: the user's `gpg`. App: `dart_pg`, pure Dart |

## One-to-one conversations

### Identities and the invitation

There are no accounts. For every conversation, each side makes a fresh
Ed25519 key pair, so two conversations of the same person cannot be linked by
their keys.

Each side writes to a DHT record of its own. The inviter creates theirs and
gives the invitee an invite code: the conversation's id, the inviter's
record key with its encryption key, the inviter's identity public key, a
random secret, and a key pair that can write exactly one subkey of the
inviter's record. The invitee creates a record of its own and announces
itself in that one subkey: its identity public key and, encrypted for the
inviter, the key of its record. The announcement is signed with the
invitee's identity key and carries a keyed hash made with the invite's
secret.

The invite code is a secret until it is used. Anyone who obtains it first can
join in the invitee's place; the **safety code** exists to detect that, and
the real invitee is told the invite was used by someone else, because the
inviter's header names the identity it accepted. Anyone who obtains the code
later can read the inviter's stored values, though not the messages inside
them, and can write over the announcement, which the inviter no longer
reads. They cannot write to either side's messages or header, and do not
learn where the invitee's record is.

Every header is signed with its writer's identity key and carries a count
that only grows, so one that was forged, or an old one published again, is
ignored.

A [personal relay](#personal-relay) opens records for a phone and so learns
the key pair in the invite code. It does not learn the invite's secret or
any identity secret key: it cannot make an announcement the inviter would
accept, and the invitee takes the inviter's identity from the code itself,
not from what the relay returns. The relay can still withhold or delay
what it carries.

**Conversations started with an earlier version** have none of the keys
described below. Their history is kept and shown, but nothing is sent or
read in them any more: start again with a new invite.

### Safety code

The safety code is the first 128 bits of the BLAKE3 hash of the two public
keys, in sorted order, shown as eight groups of four hex digits. Both sides
see the same code if and only if they hold each other's real keys. Comparing
it in person or on a call is the only protection against a key swapped during
the invitation, and Kast cannot do it for you.

### Keys that change

One-to-one messages are encrypted with a Double Ratchet, after
[Signal's specification](https://signal.org/docs/specifications/doubleratchet/).
Every message has a key of its own, which is deleted once used.

**Starting a session.** Each side always publishes an *offer* in its signed
header: a one-time X25519 key and a one-time ML-KEM-768 key. The other side
answers it with a one-time X25519 key and an ML-KEM ciphertext, in its own
signed header. The first key of the session is derived with HKDF-SHA256 from
three X25519 results (identity with one-time key, both ways round, and
one-time with one-time key) and the ML-KEM secret, bound to the
conversation, both identities and everything exchanged. An offer that was
used is replaced and its secret keys are deleted. The invitee answers the
inviter's offer when accepting.

**Within a session.**

- Each message's key comes from a chain that moves on through HMAC-SHA256
  and cannot be turned back. That is *forward secrecy*: a phone taken today
  does not hold the keys of messages it has read.
- When the direction of the conversation changes, a new X25519 key goes with
  the message and its result is mixed in. That is *recovery*: someone who
  copied the keys once is shut out after each side has written and read,
  provided they did not interfere in the meantime.

**What it does not do.**

- It does not protect the history that the phone shows. Whoever can open the
  profile reads that, whatever became of the keys. Delete messages to be rid
  of them.
- The key of a message that has not arrived is kept until it does: at most
  2,000 per session, and at most two earlier sessions. The keys of a message
  that you sent cannot be derived again on your side.
- It cannot remove what a disk still holds of an overwritten file, or what
  memory held. Dart gives no way to wipe memory.
- ML-KEM is used when a session starts, not at every turn as in Signal's
  newer design. Someone with a quantum computer who copied a session's keys
  once can follow that session. The identities and signatures are Ed25519,
  so someone who has a quantum computer *during* a conversation can
  impersonate either side.
- Someone who holds an identity's secret key can start a new session in its
  owner's name.
- Groups work differently, and recover more slowly: see [Groups](#groups).

**New sessions.** A backup holds no session keys, since going back to old
ones would undo all of this. After a restore the two sides agree on new keys
by themselves. The app then encrypts again those of its own messages that
the contact had not confirmed. Not recovered are messages the lost phone had
confirmed after the backup was made, and unconfirmed ones from the Linux
client, which keeps no history. They are shown as unreadable. A Linux
profile that was put back from an older copy needs `kast renew <contact>`;
until then it either refuses to read the conversation or goes on with keys it
had used before.

### A message

1. The message is a small JSON object: a sequence number, a timestamp, the
   text, and optionally the description of a picture.
2. It is encrypted with XChaCha20-Poly1305 under its own key with a random
   nonce. The conversation, the side that sends, the session, the ratchet
   key and the message's number are associated data.
3. The sender signs the ciphertext together with all of these, with their
   Ed25519 key, so that nothing can be moved to another place or
   conversation.
4. The result is stored in the sender's part of the record, and also sent
   directly over a Veilid private route when the contact has one.

The receiver checks the signature against the contact's key before doing
anything else with a message, decrypts it, and accepts each sequence number
once, so a stored message cannot be replayed. The session, the ratchet key
and the number are readable to whoever can read the record.

Because messages are signed, a contact can prove to others that you wrote
something. Signal avoids this; Kast does not.

### Storage in the DHT

Veilid encrypts the values of a record with the record's own encryption key,
which is part of the record key in the invite, and signs them with the
writer's key. The nodes that store a record do not have its encryption key.
Kast's own encryption sits inside that.

Messages wait in the record until the contact has read them. The reader
confirms up to which message it has read, in its own header, and the sender
then reuses the space. A message that could never be read (damaged, or
protected by a layer the reader does not have) is counted as read, so that it
does not block the ones after it; the reader sees a placeholder.

### What others write

A header, a message, a group's member list and an invite code are written by
someone else. Both clients check them for type and range before anything acts
on them, so that a number, a list or a name of any size a writer chooses does
not exhaust the phone or lead it into its own records; the app's checks and
limits are in `app/lib/wire.dart`, and
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#what-is-taken-from-others) lists
them. Conversation headers and messages are signed as well; what a contact
signs is still checked in the same way.

## Groups

A group has no shared record and no server. Each member owns a record that the
others read. Nobody has to be online for the others to write, to let someone
in or to renew their keys: what one member leaves for another waits in the
network, like a message.

**Who may do what.** The person who makes a group is its *creator*, and can
appoint *admins*. The creator and the admins invite people and remove members.
Only the creator appoints admins, takes that back, and removes an admin.
Members can do none of this.

**Joining.** An invitation makes nothing by itself: it waits, in the inviter's
conversation, until the user answers it (Join or Decline in the app, `kast
group-join` or `kast group-decline` in the Linux client), and declining sends
nothing. At most eight per contact are kept. Whoever joins can write once the
device of the person who invited them has let them in. The others need not be
there.

**Members and names.** Each member makes an Ed25519 key pair for the group and
is identified by it, not by a name. The names are given by whoever invited
them, and nothing checks them; the app's group details say so. The app
publishes for each member the name they chose for themselves when it knows it,
shows names that are unique in the group and never "You", and gives a member
a contact's picture only where this phone recorded that they are that
contact, not because the names match.

**The list of members** is not kept by anyone in particular. It follows from
statements such as "add this key", "remove this member" or "this member is an
admin", each signed with the key of whoever makes it. Every member keeps all
of them and passes them on. The invitation, which comes over an encrypted
one-to-one conversation, carries the creator's public key, and all authority
is checked back to it. If two admins act at the same moment both statements
count, and the creator has the last word on who is an admin. Whoever was
removed stays removed: to come back they join anew, with a new key.

**A key for every message.** Every member makes the keys for their own
messages: a chain that moves on through HMAC-SHA256 with every message and
cannot be turned back. Each message is sealed with its own key
(XChaCha20-Poly1305), with its pictures' and files' keys inside it.

The member hands the chain, as it stands at that moment, to each of the
others: sealed in a *box* that waits in the member's record. A box is sealed
to one-time keys that its reader publishes, an X25519 key and an ML-KEM-768
key, and opens only for whoever holds both. So whoever joins gets no key of an
earlier message.

A member begins a new chain, by their own device alone,

- when someone was removed or has left;
- when the present one is more than a day old and was used;
- after a restored backup.

The one-time keys are replaced when they are an hour old and were used, and
deleted an hour after that.

**Headers** are signed with the member's key in the group. The list of
members, their names and where a member goes on after a removal are sealed in
them for the members.

What stays readable to whoever holds a record's key, such as a personal
relay: the message counter; the tags of the members (short forms of their
keys, not their names), how far this member has read each of them and which
keys they have; the keys of extra pages; whether the member left, and the
tags of those they moved away from. Read confirmations are published in groups
whatever the presence setting says.

What this gives and does not give:

- **Forward secrecy, with a delay.** A phone taken today does not hold the
  keys of the messages it has read. But someone who had also recorded the
  records from the network can, with the one-time keys still on the phone,
  open the boxes of the last hour or two of use, and with them the messages
  written since those boxes were made. While the app is not running nothing
  is deleted, so what was current when it last ran stays open. The history the
  phone shows is not protected, and the key of a message that has not arrived
  is kept until it does.
- **Recovery is slow.** Someone who copied a member's keys once can read each
  of the others until that one begins a new chain, about a day while they use
  the group, and can go on reading only if they still have one-time keys that
  are in use. A member who does not come online renews nothing.
- **Resistance to a quantum computer** covers what messages say, since
  ML-KEM-768 is part of every box. The signatures do not resist one.
- Someone who joins cannot read what was written before.
- Holding a record's key is not enough to read a group or to write in it. A
  personal relay holds those keys and none of the others.
- **Messages are not signed one by one.** Every reader of a member holds that
  member's chain, so a member who also obtained the keypair of another's
  record, from their personal relay for example, could put messages there in
  their name.
- **An admin is trusted with who reads the group.** They can let in anyone,
  who then reads all that follows. The app shows who is in it.
- A member who is away for long can lose messages: at most 16 boxes wait for
  each reader, fewer in a large group.
- The extra encryption layer does not apply to groups.
- **Groups made with earlier versions are closed.** Their history stays
  readable on the phone, and nothing is sent or received in them.

### Removing a member, and leaving

A removed member still holds the keys the others were writing with, and the
keys of their records. So each of the others, when their device learns of the
removal, **goes on by itself in a new record with new keys**:

1. The admin's device signs the statement and passes it on in its record. The
   others find it there, or with any other member who has it.
2. Each device begins a new chain, hands it to those who remain, and makes a
   new record.
3. In its old record it writes a last header, which says that it goes on
   elsewhere and whom it leaves behind. Where to is sealed with the new keys.
4. The others read the old record to its end and go on in the new one. A
   member is recognised by their key, which stays the same.

Message numbers continue across the move, and nothing is copied: what each
device already received stays on that device. Someone leaving has the same
effect.

What this does and does not give:

- The removed member, even with a modified client, cannot read what is written
  to the new records. They were never told the records or given the keys.
- **It is not instant.** What a member writes before their device has seen the
  removal can still be read by the one who was removed. The app looks for
  news whenever it is connected.
- They keep everything they received before.
- What the removed member wrote last may not reach someone who learns of the
  removal first.
- If the creator leaves or never comes back, the group goes on with its
  admins. Without any admin it goes on too, but nobody can be added or removed.
- The removed member can see, from the old records, that they were removed
  and when each of the others moved on.

## Pictures

A picture is encrypted with XChaCha20-Poly1305 under a fresh random key before
it leaves the device. The key and nonce travel inside the message, so
whatever protects the message protects the picture. The encrypted picture is
stored either:

- **in the DHT**, cut into parts of 32 kB across one or more records made for
  it, or
- **on a relay**, if the two contacts share a channel on one. One side
  offers a relay: in the app, its owner's [personal relay](#personal-relay);
  from the Linux client, any relay. The other is shown its address and must
  accept: the other relay would otherwise see their address, or with a
  personal relay of their own the address of that relay, which at home is the
  address of the house. It is taken into use without asking only by a phone
  with a personal relay that reaches it through Tor, and asked about after all
  if that setting is turned off. The
  one who offers creates a channel named by the SHA-256 of a random 32-byte secret
  and sends the secret inside the conversation, signed and encrypted like any
  message. Each request to the channel presents the secret, which the relay
  hashes and compares in constant time; it keeps only the hash. So only the
  two contacts can leave, fetch or delete blobs in their channel, provided the
  connection to the relay is HTTPS: over plain HTTP, anyone on the path can
  read the secret and then use the channel, though still not decrypt what it
  holds. The relay sees the encrypted bytes, their size, the times and the
  network addresses of both sides, and that these two addresses belong
  together. A relay's operator can also delete or withhold blobs. Accepting a
  relay therefore means trusting the contact's choice of server with your
  address. Messages never go through a relay, and groups do not use one.

The app makes a picture or a profile picture it sends from the pixels alone:
it is decoded on the phone, drawn onto an empty bitmap and encoded anew, and
the new file is looked through before it is used, so that location, camera and
other metadata do not go with it. This has not yet been verified on real
camera output on a device. Some things go unchanged, with whatever they
carry: files sent as files, GIFs forwarded or shared in from another app, and
shared-in images that Android cannot decode, which are sent as files. The
Linux client sends pictures as they are.

Files are sent the same way, unchanged, with their name inside the message.
The receiving side never uses that name as a path. The app keeps every picture
and file it fetches under a name of its own, and applies the sender's name,
cleaned of directories and of hidden or direction-changing characters, only
when the user shares the file or saves it to Downloads. The Linux client saves
under a random name of its own, followed for a file by its reduced name, and
never writes over a file. A file is not opened or scanned by Kast. Treat a
received file as you would an email attachment.

An attachment at an `http://` or `https://` address, a form from before
relays in which the sender chose the server, is never fetched, by the app or
the Linux client.

Before decoding a received picture, the app reads the size its header states.
It shows pictures of at most 8192 pixels a side and 2^24 pixels in all, and
profile pictures of at most 1024 a side and 2^20 pixels; a larger one is not
kept.

## Voice calls

A call is possible only between two contacts who share a channel on a relay,
and only from the Android app.

**Signalling.** Ringing, answering, declining and hanging up are messages in
the conversation, with a text that the apps recognise and do not show. They
are protected exactly like other messages, the extra layer included when it
is on; with the layer on, a call message that arrives outside it is ignored.
The first message carries a random 32-byte key and a random 128-bit call
identifier. A ring older than 45 seconds is shown as a missed call.

**Sound.** The microphone is encoded with Opus (16 kHz, mono, 20 ms frames,
24 kbit/s at a constant bit rate) by Android's own codec. Each frame is
sealed with XChaCha20-Poly1305 under the call's key. The nonce is one byte
that says which side sent it followed by the frame's number, so the two
directions never share a nonce. A frame is sent as its 8-byte number and the
sealed sound. The receiver plays a frame only if it opens and its number is
above that of the last one played, so a frame cannot be replayed, reordered
or moved to the other direction. The key is forgotten when the call ends.

**What the relay learns.** Both addresses, that the two are in a call, when
and for how long, and the number of frames. Not the sound. Frames are of
constant size so that their length says nothing about the speech, which
variable-rate voice coding is known to leak; whether one side is muted is
hidden for the same reason, since a muted phone sends encoded silence at the
same size. The relay can drop or delay frames, or end the call.

**Limits.**

- The call's key is as secret as the message it was sent in, whose own key is
  deleted once read. The Linux client's and the app's history do not show
  call keys.
- Nothing authenticates the caller beyond the conversation itself. That is
  the same guarantee as for a message.
- The phone does not ring unless Kast is connected when the call is made.
- Android's echo canceller and noise filter process the sound on the device
  before it is encoded.

## Personal relay

A personal relay is a server that its owner sets up so that their phone no
longer joins the Veilid network. The relay runs the Veilid node; the phone
sends it each operation it would have done itself, and receives what the
network sends over one connection it keeps open. The owner's contacts need
do nothing and notice nothing, except that messages sent while the owner's
phone is away are marked as held.

**What stays on the phone.** Every key is still made on the phone, and every
message is still signed and sealed there before anything is handed to the
relay. Identity keys, the keys of the extra layer, picture keys and call
keys never leave it.

**What the relay is given.** To read and write the records of your
conversations it needs their record keys, which contain Veilid's record
encryption key, and the keypairs you write them with. It is given those,
for every conversation and group you have. It also holds your route, the
address at which your contacts reach you directly.

**What follows from that.**

| | A personal relay |
| --- | --- |
| One-to-one messages, pictures, files | cannot read: sealed with a key agreed between the two identities |
| Anything under the extra layer | cannot read |
| Calls | cannot hear: sealed with a key sent in the conversation |
| Group messages, group pictures and files, member names, the group's name | cannot read: sealed with keys that each member hands to the others, sealed to one-time keys of theirs |
| Group headers | can read: message counters, the tags of the members with what you have read of each and which keys you have, the keys of extra pages, whether you left, whom you moved away from. On each message: its epoch |
| Conversation headers | can read: message counters, read confirmations, routes, public identity keys, the keys of extra pages |
| Who you talk to, when, how much | sees all of it, for every conversation, and your phone's address |
| Forging a one-to-one message from you | cannot: it lacks your identity key |
| Putting its own key in place of a contact's | cannot: the inviter's key is in the invite code, and the invitee's announcement needs the code's secret |
| Posting in a group as you, or removing members | cannot: it lacks your signing key in the group and the message keys |
| Withholding, delaying, dropping | can, in both directions, without either side being able to tell at once |
| Damaging your records | can: it could overwrite a header or a message with rubbish; your contact's app would reject it, and the conversation would stall |
| Changing the counts in your headers | cannot go unnoticed: a conversation's header is signed with your identity key, and a group header with your signing key in that group |

A relay run by someone else is therefore someone who can map your contacts,
and see how large and how active your groups are. Kast's relay is built to be run by its user. The
relay opens no account without its setup key, and none at all when it was
started without one, so that nobody can open an account on it uninvited,
and by default it takes four accounts.

**The account.** The phone makes a random 32-byte secret; its SHA-256 names
the account. Opening the account needs the relay's setup key, once, which
the app does not keep. Every request after that presents the secret, which
the relay hashes and compares in constant time. Whoever learns the secret
can act as the phone towards the relay: read every header, and receive what
arrives, still sealed. Over plain HTTP anyone on the path can learn it, so a
personal relay must be reached over HTTPS; the app does not refuse an
`http://` address, but before setting up a relay over plain HTTP, other than at
a numeric local-network address or a hidden service, it asks whether to send
the setup key and the account's secret unprotected. The setup key is hidden as
it is typed. The secret is kept in the app's encrypted
profile.

**Through Tor.** With "Reach relays through Tor" on, or for a relay whose
address ends in `.onion`, the phone makes every connection to that relay
through the Tor client inside the app: the account's requests, the
listening connection, channels and calls. Tor is given the relay's name and
looks it up itself, so no lookup leaves the phone outside Tor. The relay
then sees an address of the Tor network, not the phone's; everything else
in the table above is unchanged, and so is what Tor cannot hide: the times
and sizes of what passes, which the relay sees anyway. A hidden service is
reached over plain HTTP, because Tor encrypts the connection to it and the
address itself is the service's public key; the warning about `http://`
does not apply to it. A phone without a personal relay still joins Veilid
directly, with or without this setting. Tor is the Tor Project's own
program, as built for Android by the Guardian Project
(`info.guardianproject:tor-android`); Kast has not reviewed it. Calls
through Tor keep their constant frame size and encryption, and gain a
delay.

A relay started with `--onion` is a hidden service by means of Arti, the Tor
Project's Tor written in Rust, built into the relay; Kast has not reviewed
it either, and it is younger than the Tor most hidden services run on. The
key of the `.onion` address is a file under the relay's data directory, as
readable to whoever runs the machine as everything else there. The hidden
service keeps the relay from learning who connects; it does not hide where
the relay is, since its Veilid node joins that network from the machine's
own address.

**Several accounts on one relay** share its Veilid node. An account can only
read or write a record it opened itself. A write needs the writer key that
account gave, a record is held under one encryption key by all who opened it,
closing or deleting it takes effect when the last of them lets go, and a call
over a route is answered only by the account it was passed to. So two people
on one relay who share a conversation do not get in each other's way. One limit
remains: another account that knows a record's key can open it first under a
wrong encryption key, and the others cannot open it until that account closes
it. The accounts are separated by the relay's bookkeeping, not by anything
cryptographic: the relay's operator sees everything every account holds.

**While the phone is away** the relay answers a message sent over your route
with `held`, and the sender's app shows it as held by your relay, not as
received. Read confirmations are still written by your phone only. Your
contacts can tell that you use a relay, and, by asking over the route,
whether your phone is connected to it right now: that is how the app shows
"Online" truthfully for a contact behind a relay. "Hide when I'm online"
publishes no route and so prevents both.

**Reaching other relays.** A phone with a personal relay never connects to a
contact's relay from its own address. Through Tor it does, since the
contact's relay then learns no address at all: when that relay is a hidden
service, or when "Reach relays through Tor" is on. Otherwise its own relay
does, when asked for a channel there, so the
contact's relay sees a server's address and not the phone's. The relay
passes on only requests for a Kast relay's channels, with the secret of
that channel, and refuses addresses inside its own network, reserved ranges
and IPv6 forms that carry such an IPv4 address, so that an account cannot be
used to reach what only the relay's machine can. (`--allow-private-relays`,
for testing, lifts this.) Before a phone uses a contact's relay at all, its
user is asked, as under [Pictures](#pictures). Between two people who both have a relay, pictures, files and calls travel phone →
relay → relay → phone, still sealed end to end.

**What the relay holds out against.** It limits the size of a request's head
and body and the time each may take, the number of connections, what each
account and channel can take, and guesses at the setup key: after ten wrong
keys in a minute, counted for the whole relay, no setup key is looked at for
the rest of that minute, so anyone who can reach the relay can also block new
setups. There is no limit per client address: 512 idle connections can hold
the relay for up to 150 seconds. It has not been load-tested.

**If the relay is down** nothing is sent or received, and the app says so
and keeps trying. It does not join Veilid by itself in the meantime.
Messages sent to you meanwhile wait in the DHT as they always do.

## Your profile

A name and a picture set in the app are sent to each contact as a message in
the one-to-one conversation, signed and encrypted like any other. The picture
is stored once, encrypted under a key of its own, and every contact receives
the same key, so contacts who compare notes can tell they know the same
person. With the extra encryption layer on, the profile travels inside it
when the contact runs this version, and under the base encryption only when
they run 1.0.0-beta.1 or their layer is not set up. A received name is shown but never replaces the
name the user chose for the contact unless they ask.

## Deleting messages

"Delete for me" removes a message and its attachment from the device. It does
not overwrite the storage, and it does not remove the message from the
network if the contact has not fetched it yet.

"Delete for everyone" also sends a request naming the message's number. In a
one-to-one conversation the request is signed and encrypted like any message,
and a sender can only name messages of their own. It is a request: the other
side's app removes its copy, but nothing can force that, and the text may
already have been read, copied or shown in a notification. An encrypted
attachment already stored in the DHT stays there until it expires, unreadable
without the key that was in the deleted message. One held by a private relay
is deleted from it when the sender deletes for everyone.

## Extra encryption

A conversation can carry a second layer, chosen per contact and turned on by
both sides (app: conversation menu, "Extra encryption"; Linux:
`kast extra <contact> <kind> …`). The text and the picture description are
encrypted first by the layer, and the result is then signed and encrypted as
any other message. The layer adds protection and never replaces the base
protocol: if the layer were broken, messages would be as safe as without it.

Inside the layer, the payload names its conversation and its sequence number,
and the receiver checks both, so a payload cannot be moved to another message.

A request to delete a message, a profile and a word about a personal relay
(its address and the secret for it) also go inside the layer, when the
contact runs a version that reads them there: one whose headers are signed.
For a contact on 1.0.0-beta.1 they go under the base encryption only, as
before, and so does one that could not be sealed. Two things always travel
outside the layer: the public keys for it, and an invitation to a group,
which carries the group's key and has to be acted on by a side whose layer
is not set up. Groups do not use the layer.

| Kind | How the key is obtained | What it adds |
| --- | --- | --- |
| **Shared secret** | Argon2id of a passphrase both sides typed, salted with the conversation id | A key that never crossed the network. Also resists a quantum computer, as far as the passphrase is strong. |
| **Post-quantum keys** | Each message carries an ML-KEM-768 ciphertext for the contact's public key; the message key is the BLAKE3 hash of the secret it carries | A second ML-KEM key, for every message and compared by hand. The base encryption uses ML-KEM as well, once per session. |
| **OpenPGP keys** | An OpenPGP message, signed by the sender and encrypted to the contact | Keys the user already controls and can keep on other devices; a second, independent signature. |

For the first two, the payload is encrypted with XChaCha20-Poly1305 under a
random nonce, with the kind, the conversation id and the sequence number as
associated data.

### What the post-quantum layer does and does not do

It protects **confidentiality** against an adversary who records traffic now
and gains a quantum computer later. Authenticity still rests on Veilid's
Ed25519 signatures: an adversary with a quantum computer at the time of the
conversation could forge messages. The exchange of ML-KEM public keys is not
itself post-quantum authenticated, so compare the key fingerprints (the first
128 bits of the key's SHA-256) in person or on a call. The network layer
beneath, Veilid's own node-to-node encryption, is not post-quantum.

You can let the app or the client make a key pair, or supply your own as its
64-byte seed. Each ML-KEM message carries about 2 kB of key material, which
leaves room for roughly 900 characters of text.

### Rules the layer enforces

- With a layer set, a message is never sent without it. If sealing fails, an
  empty placeholder is sent in its place and the message is shown as not
  sent.
- A message that arrives without the layer while one is set is shown with a
  warning that it was not protected. The one exception is a message that is
  shown as a key, which is public by nature and must be able to arrive before
  the layer works: the prefixed ML-KEM key with nothing else, or exactly one
  armored OpenPGP public key block, with no attachment. A call or a reaction
  that arrives outside the layer is ignored.
- Some things travel outside the layer, under the base encryption only:
  requests to delete, relay offers and answers, group control messages
  (invitations, replies, moves, new secrets) and your profile.
- The app asks before it replaces a key that is set, or switches the layer off
  or to another kind.
- A message that cannot be opened is never shown as text.
- Messages in transit when the setting changes cannot be read afterwards.

### Limits of the layer

- It does not hide that a message was sent, when, or roughly how large it is.
- The shared secret is only as strong as the passphrase. Twelve characters is
  the minimum the clients accept, not a recommendation.
- No layer adds forward secrecy: all three use long-lived keys. The base
  encryption beneath has it.
- The Dart libraries `pqcrypto` and `dart_pg` have, to our knowledge, not been
  independently audited, and being pure Dart they are unlikely to run in
  constant time. This is a further reason why the layer is only ever added on
  top of the base encryption.
- `dart_pg` 2.1.0 fails to check some valid Ed25519 signatures, those in which
  one of the two numbers begins with a zero byte: roughly one in a hundred.
    Seen while making keys, where the app now tries again. The same code checks
  messages, so a genuine message signed by a contact's Ed25519 key would at
  times fail to verify in the app; that has not been observed or measured.
  Nothing forged is accepted because of it. The Linux client uses `gpg` and
  is not affected.
- The Linux client accepts an OpenPGP message only if it is encrypted to a key
  of yours and signed by the contact's pinned fingerprint. It refuses expired
  or revoked keys and passphrase-encrypted messages, contacts no key server,
  and takes at most 64 KiB of text from 256 KiB of armor.
- An imported OpenPGP private key is stored on the phone with its passphrase,
  protected like the rest of the profile. Hardware tokens are not supported
  in the app. On Linux, `gpg` keeps the keys and can use a token.

## On the device

### Android

- **Profile.** Conversations, their secret keys, message history and settings
  are stored in one file, encrypted with AES-256-GCM. Its key is itself
  encrypted by a key that the Android Keystore generates and does not release,
  so a copy of the file is of no use on another device. The key is not bound
  to the screen lock: while the phone runs, the app can open the profile
  without the user being present.
- **Pictures** received or sent are stored unencrypted in the app's private
  directory, relying on Android's file encryption. So is Veilid's own state.
- **Android's own backups.** The app is excluded from Android cloud backups
  and device-to-device transfers. Moving to a new phone is done with a backup
  file of Kast's own: see [Backups](#backups).
- **Screenshots** can be blocked in Settings, which also blanks the preview in
  the list of recent apps.
- **Notifications** show the message text unless "Hide message text in
  notifications" is on; with it on, a group's notification is titled
  "Group".
- **If the profile cannot be encrypted**, because the Keystore fails, it is
  stored unencrypted the first time, or not saved when an encrypted one
  already exists. Settings shows a warning in either case.
- **The invite code** is copied to the clipboard marked as sensitive, and
  taken off it after a minute.
- **Logs.** The app writes to the system log only when "Write a debug log" is
  on. The app's own lines contain the names of contacts and timings, not
  message text or keys; Veilid's warnings are copied as Veilid writes them.
- **There is no app lock**: whoever holds the unlocked phone can read the
  conversations.

### Backups

Settings → Backup writes one file holding everything in the profile:
conversations with their history, contacts, every secret key (identities,
record writers, extra-encryption secrets, an OpenPGP private key and its
passphrase if there is one, relay secrets) and settings, and optionally the
pictures and files of conversations.

- **Encryption.** A key is derived from the passphrase with Argon2id
  (Veilid's default parameters: 19 MiB of memory, 2 passes) and a random 16-byte salt. The content is cut
  into pieces of at most 1 MiB, each sealed with XChaCha20-Poly1305 under a
  nonce made of 16 random bytes chosen per backup and the piece's number.
  The last piece is marked as such in its associated data, so a file that
  was cut short, or whose pieces were reordered or dropped, does not open.
  The format is described at the top of `app/lib/backup.dart`.
- **The passphrase is the only protection.** Whoever has the file and
  guesses the passphrase reads every conversation in it and can write as
  you from then on, without your contacts noticing. For a new backup the app
  asks for twelve characters at least and checks nothing else about it; a
  backup made with a shorter passphrase still opens. Argon2id slows down
  guessing; it does not save a short or common passphrase.
- **Where it goes.** The file is written to the phone's Downloads folder,
  where other apps with access to files can copy it, and from where you can
  move it. It is not sent anywhere.
- **Restoring replaces** what is on the phone, after the whole backup has
  been opened and checked. Before a restored conversation writes anything,
  the app reads its own side from the network and carries on from the
  number it had reached there, so that an old backup does not reuse message
  numbers your contact has already seen.
- **What a restore cannot bring back.** Messages you sent after the backup
  was made are not shown on your side. Messages received after it are
  fetched again only as far as the network still holds them. A group whose
  records were replaced after the backup (a member was removed, or you left)
  is closed, because the keys of its new records were never in the backup;
  ask to be removed and invited again. In other groups the restored phone
  makes new keys of its own at once, and each of the others hands it theirs
  again the next time they are online. Group messages from before that which
  had not been read stay unreadable.
- **One phone at a time.** Nothing stops a backup from being restored on two
  phones. Both would then write as you into the same records and overwrite
  each other; contacts would see messages missing. A backup is also a way
  for someone to become you: there is no way to tell contacts that a key
  should no longer be trusted, other than starting new conversations.

### Linux

The profile, with its secret keys, is a plain JSON file readable only by its
owner (mode 0600, in a directory of mode 0700). Received pictures and files
are stored beside it, also mode 0600. Veilid's keys are stored
without the system keyring. Treat the data directory as you would an SSH
private key, and use disk encryption.

## What others can observe

Kast hides content, not all traffic patterns.

- **Nodes that store a record** see its key, the size of each value and when
  each changes. Someone who knows a record key can therefore watch how active
  a conversation is.
- **Your contacts** learn that you are online when you publish a route for
  direct delivery. "Hide when I'm online" stops that, at the price of slower
  delivery.
- **Network addresses.** Veilid routes messages and DHT operations through
  other nodes with its default safety settings, so the nodes storing your
  data should not learn your address. Kast has not verified this
  independently, and Veilid does not claim to resist an adversary who can
  observe much of the network. Your internet provider can see that you use
  Veilid.
- **A relay you share a channel on** sees addresses and timings as described
  under [Pictures](#pictures), and when you are in a [call](#voice-calls).
  If you reach it through a personal relay of your own, the address it sees
  is that relay's.
- **Your personal relay**, if you set one up, sees all of your traffic
  patterns, and more: see [Personal relay](#personal-relay). In exchange,
  your phone's address is no longer seen by the Veilid network at all, only
  by your relay.
- **Whoever watches the network** between a phone and the relay sees the
  steady stream of a call, and so that a call is taking place.
- **The QR scanner** in the app is the open-source ZXing library, which
  decodes on the device and sends nothing anywhere.

## Known gaps

These are the reasons not to rely on Kast for anything that matters yet,
roughly in order of weight.

1. **No independent review** of the protocol, of this code, or of the pure
   Dart cryptographic libraries.
2. **The ratchet and the groups' keys are new and little tried.** The
   ratchet was written for Kast, after
   Signal's design but not with Signal's library, and the way a session
   starts is Kast's own. See [Keys that change](#keys-that-change) for what
   it leaves out, and [docs/TESTING.md](docs/TESTING.md#keys-that-change).
3. **Groups are weaker** than one-to-one conversations: no signature per
   message, keys that recover from a theft only when each member has renewed
   theirs, and a removal that each member's device carries out when it next
   comes online. The way groups hand out keys and agree on their members is
   Kast's own combination of known parts, not a published protocol.
4. **There is no official signed release.** A release build without a signing
   key stops; it is signed with Android's debug key only when
   `KAST_DEBUG_SIGNED=1` asks for that, and anyone who has that key can make an
   update that Android accepts in its place. Builds meant for other people
   need a private key kept by whoever publishes them: see
   [docs/RELEASING.md](docs/RELEASING.md).
5. **Keys are verified by hand.** Nothing tells you if a contact's key
   changes, because it never does; but nothing protects an invitation whose
   safety code was not compared from someone who obtained the invite code
   and used it first. A relay that holds your writer keys can write a header
   over yours; it is not believed, being unsigned, but until yours is
   written again your side stalls.
6. **Traffic analysis** is possible for whoever knows a record key or watches
   enough of the network.
7. **One device per person.** There is no way to link devices. A
   [backup](#backups) moves everything to a new phone, but it must then be
   used on that phone only, and it is exactly as strong as its passphrase.
   The Linux client can neither make nor read one.
8. **Stored data expires.** A message or picture waits in the DHT only as
   long as the network keeps the record; how long that is while the sender
   stays offline has not been measured.
9. **No app lock**, and pictures are stored unencrypted on the device.
10. **The relay speaks plain HTTP** unless it is put behind a proxy
    that adds HTTPS, and the app does not refuse an `http://` address. A
    relay can withhold, replay or drop what it carries.
11. **Large groups are untried.** The changing keys were used on the real
    network with four members at most, for minutes: see
    [docs/TESTING.md](docs/TESTING.md#groups-without-a-fixed-centre).
12. **The personal relay has been tried only briefly**: see
    [docs/TESTING.md](docs/TESTING.md#personal-relay). The relay's HTTPS
    side was never exercised, and neither was a relay under load or one
    serving several people on a real network.
13. **The QR scanner is an older camera stack**: ZXing through the
    `qr_code_scanner_plus` plugin, chosen because it contains no Google
    services. It has been tried only briefly.
14. **Voice calls have been tried only briefly**, in silence and over a test
    relay: see [docs/TESTING.md](docs/TESTING.md#voice-calls).
15. **Only Android and Linux** exist. Nothing here has been built for iOS.

## What has been tested

The repository's tests cover the pieces that can be checked without a
network: sequence tracking, paging, value size limits, call messages, frame
numbering and nonces, which requests a relay passes on and to where, the binding of the
second layer to its message, ML-KEM round trips, the agreement of both
clients on an ML-KEM key's fingerprint, and OpenPGP sealing, signing and
rejection of a wrong signer or recipient (`cargo test`, and `flutter test` in
`app/`). The ratchet and the groups' keys are each tested in both languages
against one digest, and two or three
app engines talk over a stand-in for the network, through lost keys,
restored backups and an interruption. There are 353 tests of the app, among them tests that give
`wire.dart` hostile input, 77 of the Linux client and 58 of the relay, which
include a suite that attacks its HTTP server running in the test process.

After the security changes of December 2026 the Linux client held a
conversation end to end on the public network. The changes to the app's
Android platform code, and the app against the new relay, have not yet been
exercised on a device beyond the app starting. The relay's onion service and
its Windows build have not been re-tested since.

[docs/TESTING.md](docs/TESTING.md) lists what was tried by hand between real
devices. None of this is a substitute for a review.

## Reporting a problem

Please do not open a public issue for a vulnerability. Report it privately
to the maintainers; if the repository is hosted where private vulnerability
reports are available, use that. Say what you found, how to reproduce it and
which version or commit it concerns. There is no dedicated security contact
yet, and no bounty.
