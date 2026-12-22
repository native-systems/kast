# Changelog

## Unreleased

- Voice calls between two contacts who share a private relay. The sound is
  encrypted end to end with a key made for each call; the relay forwards it
  and cannot listen. Relays gain `--max-calls`.
- Choose the picture shown for a contact or a group. It stays on your phone
  and is shown instead of the one they sent.
- Two ticks now also appear for a message the other person read after being
  away.

## 1.0.0

First release.

### Messaging

- One-to-one conversations over the Veilid network, with no account and no
  server. Messages wait in the network for a contact who is offline.
- Contacts are added by scanning or pasting an invite. A safety code lets
  two people check that nobody sits between them.
- Groups, created and managed by one member. When someone is removed or
  leaves, the group moves to new records that they cannot read.
- Pictures and files up to 8 MB, over Veilid or through a private relay
  that two contacts agree on.
- Delete a message for yourself or ask for it to be deleted for everyone.
- Names and profile pictures, shared only with contacts.
- Archive, rename and delete conversations.

### Privacy and security

- Every message is signed and encrypted end to end.
- Optional second layer of encryption per contact: a shared secret,
  post-quantum keys (ML-KEM-768) or OpenPGP keys.
- Conversations and keys are encrypted on the device with a key held by the
  Android Keystore, and left out of backups.
- Options to hide notification text, block screenshots and hide when you
  are online.

### Network use

- Connected only while the app is open by default; optionally stay
  connected or check at intervals in the background.
- A separate choice for metered connections: use them, ask first, connect
  by hand, or never.
- A live indicator of the data being used.

### Also in this repository

- A command-line client for Linux that speaks the same protocol.
- The private relay server.
