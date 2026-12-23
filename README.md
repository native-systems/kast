<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo/kast-mono-dark.svg">
    <img src="docs/logo/kast-mono-light.svg" width="96" alt="The Kast logo">
  </picture>
</p>

# Kast

**A private messenger with no accounts and no servers.**

Kast sends messages directly between the people talking, over the
[Veilid](https://veilid.com) peer-to-peer network. Nobody runs a Kast service:
there is no company in the middle to hold your messages, your contact list or
your phone number, because Kast never asks for one.

<p>
  <img src="docs/screenshots/01-conversations.png" width="24%" alt="The list of conversations">
  <img src="docs/screenshots/02-chat.png" width="24%" alt="A conversation with pictures">
  <img src="docs/screenshots/03-group.png" width="24%" alt="A group conversation">
  <img src="docs/screenshots/10-chat-dark.png" width="24%" alt="A conversation in dark mode">
</p>

The people and messages in these pictures are made up; the photographs are
credited in [docs/screenshots/CREDITS.md](docs/screenshots/CREDITS.md).

## What it does

- **Conversations and groups.** Text, pictures, voice messages and files up
  to 8 MB. Messages wait in the network for someone who is offline and
  arrive when they return.
- **No sign-up.** You add someone by letting them scan a code, or by sending
  them the code as text. That is the whole of it.
- **End-to-end encrypted.** Every message is encrypted and signed on your
  device. A safety code lets two people check that nobody sits between them.
- **Your own extra layer, if you want one.** Per contact, add a shared
  passphrase, post-quantum keys (ML-KEM-768) or your OpenPGP keys on top.
- **You decide when it is connected.** Only while open, at intervals, or all
  the time; with a separate choice for mobile data and metered Wi-Fi.
- **Private by default on the device.** Conversations are encrypted at rest
  and left out of backups. Options hide notification text, block screenshots
  and hide whether you are online.
- **A relay of your own, if you want one.** A small server you run can stay
  on the network in your phone's place: far less data and battery, and
  messages arrive at once. It cannot read your one-to-one messages. It also
  carries pictures and files much faster than the network does.
- **Tor built in, for relays.** The app can reach relays through Tor, so
  that they do not see the phone's address, and a relay can be a Tor hidden
  service. Nothing else needs installing.
- **Voice calls** between two contacts who share a relay, encrypted end
  to end with a key made for each call.
- **Search** across every conversation, on the device.
- **Encrypted backups** of conversations, contacts, keys and settings, under
  a passphrase of yours, and a summary of the **data** the app has used.

<p>
  <img src="docs/screenshots/04-contact-details.png" width="24%" alt="Contact details with the safety code">
  <img src="docs/screenshots/08-private-relay.png" width="24%" alt="A contact offers a relay">
  <img src="docs/screenshots/09-settings.png" width="24%" alt="Settings">
  <img src="docs/screenshots/11-conversations-dark.png" width="24%" alt="The list of conversations in dark mode">
</p>

### The extra layer

Any conversation can carry a second layer of encryption that you control, on
top of the standard one. Below, two people have exchanged post-quantum public
keys: from then on each message carries a small lock, the keys' fingerprints
can be compared, and a message's details say which encryption protected it.

<p>
  <img src="docs/screenshots/05-extra-encryption-chat.png" width="24%" alt="A conversation where both sides exchanged post-quantum keys; later messages carry a lock">
  <img src="docs/screenshots/06-extra-encryption.png" width="24%" alt="The extra encryption page: off, shared secret, post-quantum keys or OpenPGP keys, with both fingerprints">
  <img src="docs/screenshots/07-message-details.png" width="24%" alt="Message details naming the standard and the extra encryption">
</p>

## Where it stands

Kast works today on Android and on Linux, and its two clients talk to each
other. It is new, and you should know three things before you rely on it:

1. **Nobody outside the project has reviewed its security.** The design and
   its limits are written down in full in [SECURITY.md](SECURITY.md). Until
   it has been audited, do not use Kast where your safety depends on it.
2. **Being connected uses a lot of data**: about 270 MB an hour, because a
   Veilid node is always talking to its neighbours. That is why Kast connects
   only while it is open unless you choose otherwise, and why it treats
   metered networks separately. In that default mode, messages arrive when
   you open the app, not before.
3. **There is one device per person.** An encrypted backup moves everything
   to a new phone, but two phones cannot share a profile, and there is no iOS
   version.

The full list is under [Limits](#limits).

## Get it

There is no store listing yet. Build the app from this repository:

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
- **No forward secrecy.** A conversation's keys do not change over time, with
  or without extra encryption. Whoever obtains a device's keys can read that
  conversation's past traffic if they recorded it.
- **Heavy data use while connected**, about 7 MB a minute on screen. Staying
  connected in the background is realistic on Wi-Fi only.
- **No push notifications.** In the default mode nothing is received, and
  nothing is notified, until the app is opened. The alternatives are checks at
  intervals, or staying connected, which costs battery and data.
- **Nothing is received after a reboot** until the app is opened.
- **One device per person.** No multi-device. The app saves and restores an
  encrypted backup, which is how a profile moves to a new phone; the Linux
  client has none.
- **Invite codes are bearer secrets.** Whoever holds one can take the
  invitee's place. Compare safety codes to rule that out.
- **About 1,000 unread messages per contact are kept in the network.** Someone
  who stays away for more loses the oldest. How long the network keeps the
  records of a sender who stays offline has not been measured.
- **Groups are simple.** Only the creator adds and removes members, a group
  holds about 20 people, and delivery takes seconds because it goes through
  the DHT. Group messages are sealed with one key shared by the members,
  not signed one by one. When someone leaves or is removed the group moves
  to new records and a new key, which needs the creator's device to be
  online. See
  [SECURITY.md](SECURITY.md#groups).
- **Pictures and files over Veilid are slow**, and stay in the network until
  it drops them. Whether location data inside a photo is always removed
  before sending has not been checked.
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
