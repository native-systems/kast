# kast

A proof-of-concept serverless messenger built on the [Veilid](https://veilid.com) network.
There is no central server: peers find each other and exchange messages through
Veilid's DHT and private routes.

The repository holds two clients that speak the same protocol:

- a Linux command-line client (Rust, `src/main.rs`)
- an Android app (Flutter, `app/`)

This is an experiment, not a product. See [Limits](#limits) before relying on it,
and [SECURITY.md](SECURITY.md) for what is protected, with which algorithms, and
what is not.

## How it works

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

## Linux client

Requires a Rust toolchain.

```
cargo build
./target/debug/kast -p alice invite bob        # prints an invite code and its QR code
./target/debug/kast -p bob accept alice <code>
./target/debug/kast -p alice chat bob          # type lines to send; ctrl-c to quit
./target/debug/kast -p bob send alice "hello"  # send one message and exit
./target/debug/kast -p alice contacts
./target/debug/kast -p alice group-create team bob carol   # invite contacts to a new group
./target/debug/kast -p alice chat team         # groups are opened by name, like contacts
./target/debug/kast -p alice send bob --picture cat.jpg   # over Veilid, or through the relay shared with bob
./target/debug/kast -p alice relay bob https://relay.example.org   # propose a private relay to bob
./target/debug/kast -p bob relay alice accept             # or decline; `off` stops it, no argument shows it
./target/debug/kast -p alice send bob --file report.pdf   # any file up to 8 MiB, under its own name
./target/debug/kast -p alice unsend bob 12                # ask bob's client to remove your message #12
./target/debug/kast -p alice profile bob --as Alice --picture me.jpg   # tell bob your name and picture
```

Received pictures are saved under `.kast/<profile>/media/`.

A profile handles one conversation at a time, so a group invitation is taken up
when the invited profile next runs `chat` with the inviter, and the creator
learns of it when it next runs `chat` with that contact.

`-p` selects a profile. Each profile is a separate identity and Veilid node,
stored under `.kast/<profile>/`.

### Extra encryption

A second layer of encryption can be added per contact, on top of the standard
one. Both sides must set the same kind. [SECURITY.md](SECURITY.md#extra-encryption)
describes what each kind adds.

```
kast -p alice extra bob                          # show the current setting
kast -p alice extra bob psk "a long passphrase"  # a secret both sides type in
kast -p alice extra bob mlkem                    # post-quantum: prints your ML-KEM-768 public key
kast -p alice extra bob mlkem <bob's public key> # ...then add the contact's key
kast -p alice extra bob mlkem --seed <base64>    # use your own key pair, given as its 64-byte seed
kast -p alice extra bob pgp <fingerprint>        # OpenPGP, to a key in your gpg keyring
kast -p alice extra bob off
```

With `pgp`, the client calls your own `gpg` to sign and encrypt each message, so
your keys stay in your keyring (`--signer` picks the signing key). The contact's
public key must be in the keyring, and is named by its full fingerprint.

`cargo test` runs the client's unit tests.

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

Voice calls through the relay are not built.

In the app, a relay is proposed, answered and stopped from the contact's
details → **Private relay**. A picture is scaled to at most 1600 pixels a side
before sending. A received picture is fetched automatically from the DHT or
from the relay both sides agreed on.
A tap on a picture opens it full screen, where it can be zoomed and saved to
the phone's gallery under Pictures/Kast.

## Android app

Requires Flutter 3.47.1 or newer, the Android SDK with NDK 28.2, and Rust 1.95.0
with the `aarch64-linux-android` target (Veilid's Flutter plugin compiles its
Rust core during the build).

```
cd app
flutter build apk --release --target-platform android-arm64
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

The first build compiles Veilid for Android and takes roughly 25 minutes; later
builds take a few minutes.

The app opens on the contact list. **New contact** offers to invite someone
(the invite is shown as a QR code, and the page turns into the chat when they
join), to scan an invite with the camera (from another phone or from the Linux
client's terminal), or to paste one as text. Chats show the time and a tick for
each message: one tick once it is stored for the contact, two once their device
confirmed it. Settings → Show delivery details adds how each message travelled.
Swipe a conversation left for Rename and Delete, or right for Archive. Deleting
removes the conversation from the phone only; the contact is not told. An
archived conversation moves to the Archived list at the bottom. Swiping right
past half the row's width archives on release, without tapping. Settings →
**Unarchive on new message** (on by default) decides whether an archived
conversation returns to the main list when a message arrives in it.

By default the app is connected only while it is on screen. It leaves the
network when it goes to the background, and rejoins and fetches missed messages
from the DHT when it returns. Settings → **Receive in the background** stays
connected instead: a foreground service (with a permanent
notification) and a wake lock keep the Veilid node running, and each message
that arrives while the app is not on screen posts a notification.

Settings → **Receive while closed** also offers a middle way: **check every 20
minutes** or **every hour**. Android then wakes the app on that schedule (15
minutes is its minimum, and it delays checks while the phone lies idle); the
app connects, fetches waiting messages from the DHT, notifies, and disconnects.
In four test runs a check took 5–43 seconds and 1–3.5 MB. Between checks the
phone is unreachable, so senders get one tick. Settings → Test a background
check runs a single one after 30 seconds.

Settings → **Online** takes the app **offline** by hand, for example
on a metered connection. Offline, the node is detached and uses no data, the
background service is stopped, and nothing can be sent or received. The choice
is kept across restarts, so the app does not join the network until it is
switched back on; it then fetches missed messages from the DHT.

Settings → **Hide when I'm online** stops publishing the private route, so
contacts always see "Away" and cannot deliver directly: messages then arrive
through the DHT a few seconds later, and senders get one tick, not two. Read
confirmations are also held back until the next message is sent.

In a conversation, the **info** button, or a tap on the name or picture, opens
the **contact details**: the name with a pencil to change it, the status, the
safety code, when the contact was added, how the conversation is encrypted, the
public keys of both sides and the record's address (tap to copy), and the
archive and delete actions. A group has the same page with its members, from
which the creator adds members or sends an invitation again.

Tapping a message opens a menu: **Copy**, **Message details** (exact time,
number, status, how it travelled and which encryption protected it), **Delete
for me**, and for your own messages **Delete for everyone**. The last one
removes the message here and sends a signed request that the other side's app
removes it too; it cannot undo what was already read, and a client that does
not know the request ignores it.

Public keys for extra encryption and invitations to groups appear as centred
notices, not as messages. Pictures keep their own proportions, within a maximum
width and height.

The paperclip beside the message field sends a **picture** or a **file**. A
file of up to 8 MB travels like a picture, encrypted under a key of its own, and
is shown with its name and size; tapping a received file saves it to
Downloads/Kast.

Settings → **Your profile** sets the name and picture your contacts see. They
are sent to each contact inside the encrypted conversation; a contact keeps the
name they gave you unless they choose yours from the contact details.

In a group's details, the creator can **remove a member**: the other members'
apps stop showing what that member writes, and the member's app stops taking
part. Deleting a group while connected tells the others that you **left**.
Both are announcements that the apps act on, not a change of keys.

New messages slide in, the picture in the header grows into the details page,
and status lines cross-fade.

Contact details → **Extra encryption** adds a second layer for that
contact: a shared secret, post-quantum keys (ML-KEM-768) or OpenPGP keys. The
page shows your public key and its fingerprint, sends or copies it, and takes
the contact's key from a message they sent or from the clipboard. Messages
protected by the layer carry a small lock beside their time; one that arrives
without it is marked "Not protected by the extra encryption", and the message
field stays disabled until the layer is fully set up. Your OpenPGP key is
created or imported under Settings → **OpenPGP key**.

Settings → **Privacy and security** also offers **Hide message text in
notifications** and **Block screenshots**. Conversations and keys are stored
encrypted with a key held by the Android Keystore, and the app is left out of
Android backups and device transfers. Settings → **Write a debug log** (off by
default) copies the activity log to the system log.

Settings → **Metered networks** decides what happens on mobile data, or on
Wi-Fi that Android treats as metered, such as a phone hotspot:

- **Ask first** (default): the app detaches when the network becomes metered.
  With the app open, a banner offers **Connect**; with the app closed and a
  "receive while closed" mode on, a notification asks once per network, and
  **Use this network** connects and fetches what is waiting. The answer holds
  until the network stops being metered.
- **Use like any network**: no difference from Wi-Fi. Combining this with
  "Stay connected" shows a warning first, whichever of the two is chosen last.
- **Connect manually**: stays detached, with no notification and no background
  checks. **Connect** on the contact list, the strip at the top of a chat, or
  the Online switch in Settings connects until the app leaves the screen.
- **Never use**: stays detached until the network is unmetered again.

Each background check asks Android for the current state of the network before
connecting, so a change that happened while the app was asleep is not missed.

Code shrinking is disabled for release builds, because Veilid loads its Android
key-storage classes from native code and the shrinker would remove them.

## Test results

One Pixel 10a on home Wi-Fi against one Linux node, Veilid 0.6.0, December 2026.
A single run of each; indicative, not a benchmark.

| Direction | Sent | Received | Over route | Acknowledgement, median / 90th pct. |
|---|---|---|---|---|
| Linux to phone, app open | 60 | 60 | 57 | 456 ms / 873 ms |
| Linux to phone, app in background, screen off | 60 | 60 | 57 | 500 ms / 810 ms |
| Phone to Linux, app open | 57 | 57 | 43 | 761 ms / 2008 ms |

Messages not delivered over a route arrived through the DHT instead. Writing a
message to the DHT took a median of 0.8–0.9 s, with one outlier of 20 s.

Data use, from Android's per-app counters:

| Mode | Data |
|---|---|
| Connected, offering relay, routing and DHT storage (Veilid's defaults) | about 1.2 GB per hour |
| Connected, with those capabilities disabled (what the app does) | about 270 MB per hour idle |
| On-demand: a 90-second session including reconnecting | 10–12 MB |
| On-demand: in the background | 0 MB |

In on-demand mode, rejoining the network took 1.1–2.5 s and the app had caught
up on missed messages 4.5–8.3 s after returning to the screen (four sessions).

### Longer history and groups

Single runs, Linux profiles on one machine and a Pixel on Wi-Fi.

| Scenario | Result |
|---|---|
| 40 messages into a 7-message ring, reader offline (Linux to Linux) | 5 extra records created; all 40 read in order; records released after the confirmation |
| More than 8 unread pages | Oldest pages given up; reader told "27 older messages are no longer available" and got the remaining 53 in order |
| 70 messages into a 31-message ring, phone offline | 2 extra records; phone read all 70 in order after reconnecting |
| 40 messages from the phone, Linux offline | 2 extra records; Linux read all 40 in order |
| Group of three Linux profiles | Every member received the others' messages; members found each other through the creator's list |
| Group created on Linux, phone invited | Phone joined by itself; messages exchanged both ways |
| Group created on the phone with two Linux contacts | Both joined; all three exchanged messages |
| Group delivery delay | 5 to 30 seconds: change notifications are not always delivered, and polling runs every 20 seconds |
| Hide when I'm online | Linux contact saw no route; its message reached the phone through the DHT in about 5 seconds |

### Pictures

Single runs. The rows about a server were measured with the earlier store server, which the private relay replaced;
the phone reached it through a tunnel over adb.

| Scenario | Result |
|---|---|
| Server alone | Upload and fetch identical; oversize refused (413); unknown or malformed ids 404; quota refused (507); expired blobs removed at start |
| Linux to Linux, one-to-one and in a group | 400 kB and 1.4 kB files fetched and identical to the originals |
| Linux to phone, server on the phone's list | Fetched and shown without a tap |
| Linux to phone, server not on the list | Shown as held by the server; fetched on a tap |
| Phone to Linux, picked in the system photo picker | Uploaded, fetched on Linux as a valid 1200×900 JPEG |
| Over Veilid, Linux to Linux, 400 and 470 kB | Stored in 13 and 15 parts in 7 to 16 s; fetched and identical |
| Over Veilid, unreachable server given | Fell back to the DHT by itself |
| Over Veilid, Linux to Linux, 2.25 and 6 MB | Stored in 3 and 6 records in 30 and 79 s; fetched and identical |
| Over Veilid, Linux to phone, 2.25 MB | Stored in 22 s; the phone fetched it in 4.3 s |
| Over Veilid, phone to Linux, 1.2 MB in two records | Stored in 5.3 s; fetched on Linux as a valid JPEG |
| Over Veilid while the machine was busy building the app | Failed twice: Veilid did not confirm every part within two minutes |
| Over Veilid, Linux to phone, 470 kB | Stored in 5 s; the phone fetched it in 1.5 s |
| Over Veilid, phone to Linux, 22 and 479 kB | Stored in 0.7 and 1.6 s; fetched on Linux as valid JPEGs |

## Limits

- **Invite codes are bearer secrets.** Compare safety codes to rule out
  interception.
- **About 1,000 unread messages per side are kept in the DHT** (eight extra
  records of 127 beyond the ring). A peer that stays offline for more than that
  loses the oldest. How long the network keeps records whose writer stays
  offline has not been measured. Missed messages are fetched sixteen at a time.
- **Groups are basic.** Only the creator can add or remove members. When
  someone is removed or leaves, the group moves to new records that they are
  never told, so they can read nothing that follows; this needs the creator's
  device to be online, and each member follows when theirs is. See
  [SECURITY.md](SECURITY.md#removing-a-member-and-leaving). Members are named as the
  creator named them. There is no order between members' messages beyond their
  own clocks, and delivery takes seconds because it goes through the DHT. The
  member list and read confirmations must fit one header, which holds roughly
  20 members.
- **Pictures are a first version.** One server holds each picture, with no
  second copy and no splitting. The sender chooses the server. A picture sent
  over Veilid is never deleted by the sender; how long the network keeps it,
  and how much data storing it costs, have not been measured. Nothing limits
  how much one address may upload. Whether location data inside a photo is
  removed before sending has not been checked. Pictures in groups have only
  been tested between Linux clients. A connection made by hand on a metered
  network ends when the photo picker opens, so the picture is then not sent.
- **No push notifications.** In the default on-demand mode nothing is received,
  and nothing is notified, until the app is opened. Staying connected in the
  background keeps the node and the CPU awake, which costs battery and data.
- **Heavy data use while connected.** A connected Veilid node is constantly
  pinged by other nodes: roughly 7 MB per minute on screen. Staying connected in
  the background is realistic on Wi-Fi only.
- **Nothing is received after a reboot** until the app is opened, even with
  stay connected turned on. (Swiping the app out of recent apps is fine: the
  node belongs to the process, which the foreground service keeps alive.)
- **Private routes are sometimes unavailable.** Veilid occasionally fails to
  build one for a minute or more; the app keeps retrying and uses the DHT path
  meanwhile.
- **One device per identity.** There is no multi-device sync, no backup, and no
  message deletion.
- **No forward secrecy.** A conversation's keys never change, with or without
  extra encryption.
- **Extra encryption is per contact and not for groups.** Messages in transit
  when its setting changes cannot be read afterwards. With post-quantum keys a
  message holds about 900 characters.
- **The Android build is signed with the debug key**, so it is not fit for
  distribution.
- **Linux client stores keys in plain files** under `.kast/`, readable only by
  their owner.
- **No iOS build.**
