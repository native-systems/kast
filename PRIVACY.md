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
| Messages waiting for an offline contact | In the Veilid network's distributed storage | Encrypted and signed; readable only with the conversation's keys |
| Pictures and files in transit | In the Veilid network, or on a private relay if you and a contact agreed on one | Encrypted with a key that travels only inside the conversation |

Deleting a conversation removes it from your device. Kast cannot delete what
your contact's device already holds; "Delete for everyone" asks their app to
do so.

## What others can observe

- **The Veilid network** carries encrypted data between nodes. Nodes that
  store a record see its size and when it changes, not its content or who
  the two parties are. Your internet provider can see that you use Veilid.
- **A private relay**, if you accept one, sees your network address, the
  sizes of the pictures and files you exchange with that contact, and when.
  It cannot read them. You are always asked before a relay is used, and you
  can stop using it at any time.
- **Your contacts** see what you send them, your name and picture if you set
  them, and, unless you turn on "Hide when I'm online", whether your device
  is currently connected.

## Third parties

- The Android app scans QR codes with Google's ML Kit, which reports usage
  statistics to Google. It does not send the content of what is scanned. If
  you prefer, paste invite codes as text instead of scanning them.
- Notifications are created on the device. Kast does not use a push service.

## Permissions on Android

| Permission | Why |
| --- | --- |
| Internet, network state | To reach the Veilid network and tell metered connections apart |
| Camera | To scan an invite's QR code, only while the scanner is open |
| Microphone, audio settings | For voice calls, only during a call. Asked the first time you call or answer |
| Notifications | To tell you about new messages |
| Foreground service, wake lock | If you choose to stay connected or to check for messages in the background, and to keep a call going when you leave the app |

## Questions and reports

See [SECURITY.md](SECURITY.md) for how the protection works and its limits,
and for how to report a problem.
