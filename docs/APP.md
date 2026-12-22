# Using the app

This page walks through the app's screens and settings. To build and install
it, see the [README](../README.md#get-it).

## Conversations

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

## Staying connected

By default the app is connected only while it is on screen. It leaves the
network when it goes to the background, and rejoins and fetches missed messages
from the DHT when it returns. Settings → **Receive while closed** → **Stay connected** keeps the app
connected instead: a foreground service (with a permanent
notification) and a wake lock keep the Veilid node running, and each message
that arrives while the app is not on screen posts a notification.

The same setting offers a middle way: **check every 20
minutes** or **every hour**. Android then wakes the app on that schedule (15
minutes is its minimum, and it delays checks while the phone lies idle); the
app connects, fetches waiting messages from the DHT, notifies, and disconnects.
In four test runs a check took 5–43 seconds and 1–3.5 MB. Between checks the
phone is unreachable, so senders get one tick. 

Settings → **Online** takes the app **offline** by hand, for example
on a metered connection. Offline, the node is detached and uses no data, the
background service is stopped, and nothing can be sent or received. The choice
is kept across restarts, so the app does not join the network until it is
switched back on; it then fetches missed messages from the DHT.

Settings → **Hide when I'm online** stops publishing the private route, so
contacts always see "Away" and cannot deliver directly: messages then arrive
through the DHT a few seconds later, and senders get one tick, not two. Read
confirmations are also held back until the next message is sent.

## Contacts, groups and messages

In a conversation, the **info** button, or a tap on the name or picture, opens
the **contact details**: the picture with a camera button to choose your own for
this contact (it stays on your phone and replaces the one they sent, until you
go back to theirs), the name with a pencil to change it, the status, the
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

In a group's details, the creator can **remove a member**. The removed person
keeps what they already received; the group then moves to new keys that they
are not given, so they can read nothing that follows. The same happens when
someone **leaves**, which is what deleting a group does for a member. Each
remaining member follows the move the next time they are connected, and a
notice in the conversation says when it happened.

New messages slide in, the picture in the header grows into the details page,
and status lines cross-fade.

## Privacy and security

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

## Metered networks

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

## Private relay

Contact details → **Private relay** proposes a relay to that contact, answers
a proposal, or stops using one. See [RELAY.md](RELAY.md) for what a relay is
and how to run one.

## Voice calls

With a contact who shares a private relay with you, a phone button appears at
the top of the conversation. Tapping it rings their phone for 45 seconds.
The first time, Android asks whether Kast may use the microphone.

- The call screen shows who you are talking to, for how long, and the relay
  the sound goes through. **Mute** stops your microphone, **Speaker** switches
  between the earpiece and the loudspeaker, and held to the ear the screen
  goes dark.
- A call goes on when you leave the app; a notification leads back to it.
- The conversation keeps a line for each call: how long it lasted, or that
  it was missed, declined or cancelled.
- A phone rings only while Kast is connected. With "only while open" and the
  app closed, the call is shown as missed the next time Kast connects.
- There are no group calls and no video.
