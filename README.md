<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo/kast-mono-dark.svg">
    <img src="docs/logo/kast-mono-light.svg" width="96" alt="The Kast logo">
  </picture>
</p>

# Kast

**A private messenger that works like the one you already use, with no
accounts and no servers.**

Kast sends messages directly between the people talking, over the
[Veilid](https://veilid.com) peer-to-peer network. Nobody runs a Kast service:
there is no company in the middle to hold your messages, your contact list or
your phone number, because Kast never asks for one.

<p>
  <img src="docs/screenshots/01-conversations.png" width="24%" alt="The list of conversations">
  <img src="docs/screenshots/02-chat.png" width="24%" alt="A conversation">
  <img src="docs/screenshots/03-group.png" width="24%" alt="A group conversation">
  <img src="docs/screenshots/12-chat-dark.png" width="24%" alt="A conversation in dark mode">
</p>

These pictures were taken during the beta tests. The people and messages in
them are made up; the photographs are credited in
[docs/screenshots/CREDITS.md](docs/screenshots/CREDITS.md).

Kast is developed and maintained by Native Systems.

> **Beta.** Version 1.0.0-beta.2 is the build handed to testers.
> 1.0.0-beta.1 cannot accept an invite made by it: see the
> [changelog](CHANGELOG.md). If someone gave you the app, start with
> [docs/BETA.md](docs/BETA.md).

## A messenger for everyone

Nothing to learn: Kast does what people expect of a messenger.

- **Conversations and groups**, with names and pictures that only your
  contacts see.
- **Pictures, photos from the camera, voice messages and files** up to 8 MB.
- **Replies.** Drag a message to the right to answer it; tap the quote to
  go back to what was answered.
- **Reactions.** Press a message long and pick an emoji.
- **Forward, copy, save and share.** Send a message on to another
  conversation, or hand it to another app. Kast is in other apps' share
  sheet too, with your recent contacts offered directly.
- **Links** open in the browser, after showing where they lead.
- **Messages for someone who is offline** wait in the network and arrive
  when they return.
- **Delete for everyone**, drafts, search across every conversation, an
  archive, and a light and a dark theme.
- **Voice calls** between two contacts who share a relay.
- **No sign-up.** You add someone by letting them scan a code, or by sending
  them the code as text. That is the whole of it.

<p>
  <img src="docs/screenshots/04-message-menu.png" width="24%" alt="The menu of a message">
  <img src="docs/screenshots/05-reply.png" width="24%" alt="A conversation with a file and an answer to one message">
  <img src="docs/screenshots/11-settings.png" width="24%" alt="Settings">
  <img src="docs/screenshots/13-conversations-dark.png" width="24%" alt="The list of conversations in dark mode">
</p>

## Private by construction

The privacy does not rest on a promise, because there is nobody to make one:
no server ever holds your messages.

- **No account, no phone number, no contact upload.** Kast knows the people
  you added and nothing else. Nobody can look you up.
- **End-to-end encrypted** on your device: every message, picture, file and
  call, one to one and in groups. One-to-one messages are signed as well.
- **A safety code** per contact lets two people check that nobody sits
  between them.
- **Peer to peer.** Messages travel through the Veilid network, from node
  to node, and never rest on a server of ours: there is none.
- **Your own extra layer, if you want one.** Per contact, add a shared
  passphrase, post-quantum keys (ML-KEM-768) or your OpenPGP keys on top of
  the standard encryption.
- **Private on the device.** Conversations are encrypted at rest and left
  out of the phone's backups. Options hide notification text, block
  screenshots and hide whether you are online.
- **You decide when it is connected.** Only while open, at intervals, or all
  the time; with a separate choice for mobile data and metered Wi-Fi.
- **A relay of your own, if you want one.** A small server you run can stay
  on the network in your phone's place: far less data and battery, and
  messages arrive at once. It cannot read your messages, pictures, files or
  calls.
- **Tor built in, for relays.** The app can reach relays through Tor, so
  that they do not see the phone's address, and a relay can be a Tor hidden
  service. Nothing else needs installing.
- **Encrypted backups** of conversations, contacts, keys and settings, under
  a passphrase of yours.
- **Everything is written down.** What is protected, what is not, and what
  leaves your device: [SECURITY.md](SECURITY.md) and [PRIVACY.md](PRIVACY.md).

<p>
  <img src="docs/screenshots/06-contact-details.png" width="24%" alt="A contact's details">
  <img src="docs/screenshots/09-message-details.png" width="24%" alt="The details of a sent message">
  <img src="docs/screenshots/10-private-relay.png" width="24%" alt="The personal relay page: what a relay does, and what it can and cannot see">
  <img src="docs/screenshots/14-privacy-settings.png" width="24%" alt="The privacy and security settings">
</p>

### The extra layer

Any conversation can carry a second layer of encryption that you control, on
top of the standard one. Below, two people have exchanged post-quantum public
keys: from then on each message carries a small lock, the keys' fingerprints
can be compared, and a message's details say which encryption protected it.

<p>
  <img src="docs/screenshots/07-extra-encryption-chat.png" width="24%" alt="A conversation with a call and an exchange of post-quantum keys">
  <img src="docs/screenshots/08-extra-encryption.png" width="24%" alt="The extra encryption page: off, shared secret, post-quantum keys or OpenPGP keys, with both fingerprints">
</p>

## Where it stands

Kast works today on Android and on Linux, and its two clients talk to each
other. It is a beta, and you should know three things before you rely on it:

1. **Nobody outside the project has reviewed its security.** The design and
   its limits are written down in full in [SECURITY.md](SECURITY.md). Until
   it has been audited, do not use Kast where your safety depends on it.
2. **Without a relay, being connected uses a lot of data**: about 270 MB an
   hour, because a Veilid node is always talking to its neighbours. That is
   why Kast connects only while it is open unless you choose otherwise, and
   why it treats metered networks separately. In that default mode, messages
   arrive when you open the app, not before. A relay of your own removes
   most of this cost.
3. **There is one device per person.** An encrypted backup moves everything
   to a new phone, but two phones cannot share a profile, and there is no iOS
   version.

The full list is under [Limits](#limits).

## Get it

There is no store listing yet. Native Systems hands the beta out as a file,
`kast-1.0.0-beta.2.apk`; [docs/BETA.md](docs/BETA.md) says how to install it
and what to try.

To build the app from this repository:

A release build needs a signing key in `app/android/key.properties` and stops
without one: see [docs/RELEASING.md](docs/RELEASING.md). For a trial build on
your own phone, set `KAST_DEBUG_SIGNED=1` to sign it with the debug key.

```
cd app
flutter build apk --release --target-platform android-arm64 \
  --dart-define=KAST_COMMIT=$(git describe --always --dirty) \
  --dart-define=KAST_BUILD_TIME=$(date -u +%Y-%m-%dT%H:%MZ)
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

The two `--dart-define` values are optional. With them, Settings → About shows
the commit and build time under the version, so you can check which build is
installed.

You need Flutter 3.50 or newer, JDK 21, the Android SDK with NDK 28.2, and
Rust with the `aarch64-linux-android` target: Veilid's Rust core is compiled
as part of the build, which takes about 25 minutes the first time and a few
minutes afterwards. [docs/RELEASING.md](docs/RELEASING.md) covers signing a
build for distribution.

The Linux client and the relay need only Rust:

```
cargo build --release --workspace
./target/release/kast --help
```

## Find your way around

| If you want to | Read |
| --- | --- |
| Try the beta you were given | [docs/BETA.md](docs/BETA.md) |
| Use the app | [docs/APP.md](docs/APP.md) |
| Use Kast from a terminal | [docs/LINUX.md](docs/LINUX.md) |
| Run a relay for you and your contacts | [docs/RELAY.md](docs/RELAY.md) |
| Know what is protected, and what is not | [SECURITY.md](SECURITY.md) |
| Know what leaves your device | [PRIVACY.md](PRIVACY.md) |
| Understand the protocol | [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| See what has been tested, and how | [docs/TESTING.md](docs/TESTING.md) |
| Contribute | [CONTRIBUTING.md](CONTRIBUTING.md) |
| Publish a release | [docs/RELEASING.md](docs/RELEASING.md) |

The repository has three parts: the Android app in `app/` (Flutter), the Linux
client in `src/` (Rust) and the relay in `relay/` (Rust).

## Limits

- **Not audited.** See above, and [SECURITY.md](SECURITY.md#known-gaps).
- **Groups recover slowly from a key theft.** Every message has a key of its
  own, deleted once read, in conversations and in groups. But someone who
  copied a group member's keys can follow each of the others until their
  device makes new ones: about once a day, while they use the group.
- **Heavy data use while connected**, about 7 MB a minute on screen. Staying
  connected in the background is realistic on Wi-Fi only.
- **No push notifications.** In the default mode nothing is received, and
  nothing is notified, until the app is opened. The alternatives are checks at
  intervals, or staying connected, which costs battery and data.
- **Nothing is received after a reboot** until the app is opened.
- **One device per person.** No multi-device. The app saves and restores an
  encrypted backup, which is how a profile moves to a new phone; the Linux
  client has none.
- **Invite codes are bearer secrets until used.** Whoever uses one first
  takes the invitee's place; the real invitee is then told the invite was
  used. Compare safety codes to rule it out. A used code opens nothing.
- **Conversations and groups made with 1.0.0-beta.1 or beta.2 have to be
  started again** once you build from this source, on all sides: see the
  [changelog](CHANGELOG.md).
- **About 1,000 unread messages per contact are kept in the network.** Someone
  who stays away for more loses the oldest. How long the network keeps the
  records of a sender who stays offline has not been measured.
- **Groups are simple.** An invitation waits until you join or decline it.
  The creator and the admins they appoint add and remove members, a group
  holds 32 people at most (tried with four), and delivery takes seconds
  because it goes through the DHT. Group messages are not signed one by one.
  A removal takes effect for each member when their device next comes online,
  and someone who joins cannot read what was written before. See
  [SECURITY.md](SECURITY.md#groups).
- **Pictures and files over Veilid are slow**, and stay in the network until
  it drops them. The app sends a picture as its pixels alone, without location
  or camera data; this has not yet been verified on real camera output on a
  device. Files sent as files, some shared or forwarded GIFs and images, and
  pictures sent by the Linux client go unchanged. See
  [SECURITY.md](SECURITY.md#pictures).
- **A relay sees a lot.** One you share a channel on sees network addresses,
  sizes and times. Your personal relay sees who you talk to and when, though
  it cannot read your messages, pictures, files or calls, alone or in a
  group. Run your own. See [docs/RELAY.md](docs/RELAY.md).
- **Voice calls need a relay**, and ring only while the other phone
  is connected. No video and no group calls.
- **Extra encryption is per contact and not for groups.** With post-quantum
  keys a message holds about 900 characters.
- **Deleting for everyone is a request.** The other person's app honours it;
  nothing can force it, and what was read was read.
- **The QR scanner is ZXing** (`qr_code_scanner_plus`), which runs entirely on
  the device and sends nothing to Google or anyone else.
- **The Linux client keeps keys in plain files**, readable only by your user.
- **Private routes are sometimes unavailable** for a minute or more. Messages
  then travel through the DHT, a few seconds slower.

## License

No license has been chosen yet. Until one is added, the usual copyright rules
apply: you may read the code, but you have no permission to redistribute or
modify it.
