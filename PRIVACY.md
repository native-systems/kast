# Privacy

Kast has no accounts and no servers of its own. This page says what leaves
your device, who can see it, and what stays.

## What Kast does not collect

- No phone number, email address or name is asked for. Your name and picture
  in Kast are optional and go only to your contacts, inside encrypted
  messages.
- There are no analytics, no crash reports and no advertising identifiers in
  Kast's own code.
- Nobody operates a directory of Kast users. A contact is added by scanning
  or pasting an invite that one of you gives the other.

## What is stored, and where

| Data | Where | Protection |
| --- | --- | --- |
| Conversations, contacts, keys | On your device only | Android: encrypted with a key held by the Android Keystore, excluded from backups. Linux: plain files readable only by your user. |
| Pictures and files you sent or received | On your device, in Kast's private storage | Not encrypted separately on the device |
| How much data the app used per day, for Settings → Data usage | On your device, in Kast's private storage | Byte counts only, kept 90 days, excluded from backups |
| Names and pictures of the four contacts you last wrote with, so that Android's share sheet can offer them | On your device, with Android's system | Held by Android, outside Kast's encryption; off with Settings → Suggest contacts when sharing |
| Messages waiting for an offline contact | In the Veilid network's distributed storage | Encrypted and signed; readable only with the conversation's keys |
| Pictures and files in transit | In the Veilid network, or on a relay if you and a contact share one | Encrypted with a key that travels only inside the conversation |

A backup made in Settings → Backup is a file in your Downloads folder,
encrypted with your passphrase. It holds your conversations, contacts and
keys; Kast does not send it anywhere, and what happens to it afterwards is up
to you.

Deleting a conversation removes it from your device. Kast cannot delete what
your contact's device already holds; "Delete for everyone" asks their app to
do so.

## What others can observe

- **The Veilid network** carries encrypted data between nodes. Nodes that
  store a record see its size and when it changes, not its content or who
  the two parties are. Your internet provider can see that you use Veilid.
- **A contact's relay**, if you accept one, sees your network address, the
  sizes of the pictures and files you exchange with that contact, and when.
  It cannot read them. You are asked before your phone, or your personal relay
  for it, connects to a contact's relay. The one exception: with a personal
  relay of your own, a contact's relay that your phone reaches through Tor,
  where it sees no address of yours, is used without asking. You can stop using
  a relay at any time.
- **Your personal relay**, if you set one up, is a server you chose. It does
  your phone's work on the Veilid network, so it sees which conversations
  you have, when you write and receive, and your phone's network address.
  It cannot read your messages, pictures, files or calls, with one contact
  or in a group. Nobody but you decides
  whether there is one, and the app says what it can see before you set it
  up.
- **Your contacts** see what you send them, your name and picture if you set
  them, and, unless you turn on "Hide when I'm online", whether your device
  is currently connected.

## Third parties

- The Android app scans QR codes on the device with the open-source ZXing
  library. Nothing about a scan is sent anywhere.
- Notifications are created on the device. Kast does not use a push service.

## Permissions on Android

| Permission | Why |
| --- | --- |
| Internet, network state | To reach the Veilid network and tell metered connections apart |
| Camera | To scan an invite's QR code, only while the scanner is open |
| Microphone, audio settings | For voice calls, only during a call, and for voice messages, only while you record one. Asked the first time you call, answer or record |
| Notifications | To tell you about new messages |
| Foreground service, wake lock | If you choose to stay connected or to check for messages in the background, and to keep a call going when you leave the app |
| Run at startup (`RECEIVE_BOOT_COMPLETED`) | Added by Android's WorkManager library, which runs the background checks and uses it to schedule them again after a restart |
| Wi-Fi state (`ACCESS_WIFI_STATE`) | Declared by the Veilid library's Android plugin |

## Questions and reports

See [SECURITY.md](SECURITY.md) for how the protection works and its limits,
and for how to report a problem.
