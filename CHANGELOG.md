# Changelog

## Unreleased

- **Conversations and groups have to be started again, and everyone in them
  must update.**
  Those made with 1.0.0-beta.1 or beta.2 keep their history, but nothing is
  sent or received in them. Send a new invite, then make the group again.
- Messages each have a key of their own, deleted once the message is read,
  in conversations (a Double Ratchet) and in groups. Someone who recorded your messages and later
  takes your phone cannot open those it had read, apart from the history the
  phone shows. See SECURITY.md, "Keys that change" and "Groups".
- Groups no longer depend on their creator's device. Each member makes and
  hands out their own keys, about once a day and when someone leaves or is
  removed, and the group goes on if its creator leaves.
- The creator of a group can appoint admins, who invite and remove members as
  well. Someone who joins cannot read earlier messages, and can write once the
  device of whoever invited them has let them in.
- The app is available in eleven languages: English, Spanish, French, German,
  Italian, Portuguese, Russian, Chinese, Japanese, Arabic and Hindi. Notices in
  a conversation, such as a missed call or a relay offered, follow the language
  in use, those from before included.
- ML-KEM-768 is part of the key agreement of every conversation, so messages
  recorded today should stay closed to a future quantum computer without
  extra encryption.
- A backup holds no message keys. After a restore, the two sides agree on new
  ones by themselves.
- Linux client: `kast renew <contact or group>`, for a profile put back from a
  copy, and `group-invite` and `group-admin`.
- Linux client: a write that the network refused because it had a newer value
  was taken for done. It is repeated now.
- Invites of earlier versions are refused, with a message that says why.

## 1.0.0-beta.2

A change to how conversations are set up. See SECURITY.md, "Identities and
the invitation".

- **Update both sides before inviting.** 1.0.0-beta.1 cannot accept an
  invite made by this version: it says the code is not valid. This version
  accepts invites made by 1.0.0-beta.1.
- An invite code is no longer a key to the conversation once it was used:
  each side writes to a record of its own. Someone who finds a used code
  can do nothing with it, and someone who tries to use it is told it was
  used. If somebody else used your invite before you, the conversation
  says so.
- A personal relay can no longer put its own key in place of a contact's
  when a conversation starts.
- Headers are signed, so nobody but their writer can change what they say
  of messages sent and read. Conversations started with 1.0.0-beta.1 get
  this once both sides have updated; for the rest, start them again with a
  new invite.
- In a group, what a member's header says of messages sent and read is
  vouched for by the part only members can make.
- With extra encryption on, a request to delete a message, your profile
  and the settings of a personal relay travel inside it.
- The relay programs are unchanged, and still say 1.0.0-beta.1.

## 1.0.0-beta.1

The first build given to testers. See
docs/BETA.md.

- The app's name for Android is now `io.nativesystems.kast`. A build under
  the earlier name, `dev.kast.kast_app`, is a different app to the phone:
  it is not updated by this one. To move, make a backup there (Settings →
  Backup) and restore it here.

- Drag a message to the right to answer it.
- A tap on the quote in an answer leads to the message it answers, and
  lights it for a moment.
- Scrolled up in a conversation, a button leads back to the newest message
  and counts what arrived meanwhile.
- Attach → Camera takes a photo and sends it.
- A message's menu has Forward: choose a conversation, and the text waits
  in its message field, or the picture or file is shown to confirm.
- What is typed and not sent stays in its conversation, and the list marks
  it as a draft, until the app is closed.
- Settings → Activity log has a button that copies the log.
- Smaller things: the reply strip slides in, the send and microphone
  buttons change with a short animation, a new reaction pops in.
- Reactions: put an emoji on a message, in a conversation or a group. It
  shows under the message with how many chose it; a tap on it adds yours
  or takes it off. Everyone needs this version: an older app ignores a
  reaction in a conversation, and shows an empty message for one in a group
  or under extra encryption. The Linux client says who reacted.
- Replies: answer one message in particular, with text, a picture, a file
  or a voice message. The answer shows who and what it answers. An older
  app shows it as an ordinary message.
- Pressing a message long opens its menu beside the message, with the
  reactions on one side and Reply, Copy, Details and the delete actions on
  the other, in place of a sheet at the bottom of the screen.
- Settings → Theme: light, dark, or the same as the phone.
- A message's menu has Save, for a picture (to the gallery) or a file (to
  Downloads), and Share, which hands the text, picture or file to Android's
  share sheet.
- Kast is in other apps' share sheet: text, pictures and files of up to
  8 MB, ten at a time. The sheet also offers the contacts last written
  with, directly; Settings → Suggest contacts when sharing turns that off.
  Pressing the Kast icon long lists the same contacts.
- Web addresses in messages are links: a tap asks, showing the whole
  address, and then opens it in the browser. Settings → Open links with a
  tap turns that off; a message's menu then has an "Open link" entry for
  each address in it.
- The address of a Tor hidden service is shown by the first and last six
  characters of its name, except where it is to be checked or copied.
- The buttons that end or decline a call are the same red in dark mode as
  in light mode.
- Tor is built into the Android app. Settings → Reach relays through Tor
  sends every connection to a relay, yours or a contact's, through Tor, so
  that no relay sees the phone's network address. It is slower, and calls
  lag.
- A relay can be a Tor hidden service: give the app its `.onion` address.
  It needs no domain name or certificate and never learns who connects. A
  contact's Android app reaches it with its own Tor, also when that contact
  has a relay of their own; the Linux client needs `KAST_TOR`. See
  docs/RELAY.md.
- The relay can be that hidden service by itself: started with `--onion` it
  joins Tor with a Tor of its own, prints its `.onion` address and keeps it
  from one start to the next. Nothing else has to be installed, no port
  opened and no certificate obtained. It then does not listen on the
  network at all, unless `--listen` says where. The relay program is larger for it.
- The app is now compiled against Android platform 37.2, which the Tor
  library needs; install it with the SDK manager before building. The
  phones it runs on are the same as before.
- The relay now always runs a Veilid node, so every relay with a setup key
  can be a personal relay. It needs more than the relay of 1.0.0 did: see
  the new values of `MemoryMax` and `RestrictAddressFamilies` in
  `kast-relay.service`.
- A call to a contact who has not accepted the relay no longer rings
  without end: their app answers that there is no relay, the call ends at
  once with that reason, and the call button goes away until they accept.
  A phone that has to accept a relay again, after its own relay was
  removed, now tells the contact so.
- In the list of conversations, notices that are only bookkeeping (a group
  moving to new keys, a relay offered or accepted, a member leaving) no
  longer bring a conversation to the top or replace its preview. Messages,
  calls and notices that ask for an answer still do.
- Groups have a key of their own, sent to each member inside the
  invitation. Messages, pictures, files, member names and the group's name
  are sealed with it, so a personal relay can no longer read a group or
  post in one. A group made earlier moves to new keys by itself once its
  creator's phone opens it; every member needs this version.
- A message sent with extra encryption that is not set up on the receiving
  phone now says so, in place of "could not be opened".
- With a personal relay, the app stays connected to it at all times, as an
  app does with its server: also while closed, with Android's notification
  for that, and on metered networks. The Online switch, "Receive while
  closed" and "Metered networks" apply only when the phone joins Veilid
  itself; Settings shows the relay's state in their place and keeps the
  choices for when the relay is removed.
- A personal relay can be paused, in Settings or on its page: the phone
  then joins Veilid itself, as if no relay were set, and keeps its account
  on the relay for later. A relay that stops answering is retried without end, every
  minute at most on screen and every five minutes in the background; a
  notification says so once when the app is closed, and the home page
  offers to pause it.
- Contact details: an Accept button when the contact offers a relay. A
  relay whose address is inside your own network is pointed out before it
  is offered to contacts.
- A relay address typed as bare numbers on the local network is taken as
  plain HTTP.
- Voice messages: the microphone button beside the message field records
  up to five minutes, sent like a file and played in the conversation. The
  Linux client and older apps receive them as a sound file.
- The QR scanner is ZXing; the app no longer contains Google's ML Kit.
- Settings → About shows which build is installed.
- Personal relay: a server of yours that joins the Veilid network in your
  phone's place (Settings → Personal relay). The
  phone keeps one light connection to it. It cannot read one-to-one
  messages, pictures, files or calls.
- Offer your relay to a contact for pictures, files and calls, from their
  details, or to every contact with one switch. This replaces typing a relay
  address per contact. Between two people who both have a relay, these
  travel from relay to relay, and neither relay sees the other person's
  phone.
- A message that reached a contact's relay while their phone was away is
  shown as held, with one tick; their conversation says they are away.
- Settings → Backup: save conversations, contacts, keys and settings, with
  or without pictures and files, into one file encrypted with a passphrase,
  and restore it on this phone or another.
- A welcome on first start, with the main ideas and a way to restore a
  backup straight away.
- The list says when the phone is connected through its relay, and warns in
  red, with a banner, when the relay cannot be reached.
- Settings → Data usage: what Kast sent and received today, over the last
  7, 30 and 90 days and day by day, with the part on metered networks and
  the part while using a relay.
- Notices in a conversation (keys, relays, calls, group changes) no longer
  carry an icon.
- Search across conversations and messages from the list.
- Leave the call screen during a call to read and write; a bar at the top
  leads back.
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
