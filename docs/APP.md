# Using the app

This page walks through the app's screens and settings. To build and install
it, see the [README](../README.md#get-it).

## First start

The first time it is opened, the app shows a welcome of a few words.
Swiping, or the dots at the bottom, leads through four more pages, one idea
each: messages go straight between phones, contacts are added with a code,
only the two of you can read, and you decide when the app connects. **Get started** leads to the contact list; **Restore from a
backup** brings back what a backup holds instead. The welcome is shown at the
first start only.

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

The **search field** above the list looks through the names of your
conversations and through what was said in them, archived ones included. Every
word you type must be there, in any order and any case. Conversations whose
name matches come first, then messages, newest first, with the words in bold;
a file is found by its name. A tap opens the conversation. Only what is
already on the phone is searched, and what a second encryption layer could
not open is not.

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

A long press on a message opens a menu beside it (a tap does too, on a
message that is text). On one side is a row of **reactions**: tap an emoji to
put it on the message, or the last button for more of them. A reaction shows
under the message, with a count when several people chose the same one; tap
it there to add yours or take yours off. Each person has one reaction per
message.

On the other side: **Reply**, **Copy**, **Save** for a picture (to
Pictures/Kast) or a file (to Downloads/Kast), **Share**, **Details** (exact time, number,
status, how it travelled, which encryption protected it, and who reacted),
**Delete for me**, and for your own messages **Delete for everyone**. The
last one removes the message here and sends a signed request that the other
side's app removes it too; it cannot undo what was already read, and a client
that does not know the request ignores it.

**Reply**, or dragging a message to the right, shows the message above the field; what you send next (text, a
picture, a file or a voice message) is sent as an answer to it, and the cross
cancels. An answer shows the name and the first words of what it answers; a
tap on that quote leads to the message itself and lights it for a moment. If
that message has been deleted from the phone, it says so.

**Forward** sends a message on inside Kast: choose a conversation, and the
text waits in its message field for you to send, or the picture or file is
shown for you to confirm. A voice message cannot be forwarded.

When you have scrolled up, a round button at the bottom leads back to the
newest message, and counts what others wrote meanwhile. What you typed and
did not send stays in its conversation, and the list shows it as a draft,
until the app is closed.

**Share** hands the message to Android's share sheet: its picture or file
with its text, or the text alone. What is shared leaves Kast unencrypted, for
the app you choose.

Kast is also in the share sheet of other apps. Choose Kast and then a
conversation, or choose one of the contacts the sheet offers directly: the
four conversations you last wrote in. Text is put in the message field for
you to send; pictures and files are shown first and sent when you confirm.
A picture is scaled down and stripped of location and camera data as one
chosen in the app would be (a GIF, or an image Android cannot decode, is sent
as the file it is), a file can be up to 8 MB, and ten can be shared at a time.
Kast refuses what comes from its own storage, so sharing from Kast to Kast
through Android's share sheet does not work: use **Forward**. Settings → **Suggest contacts when sharing** turns
the direct offers off; while it is on, Android's system holds the names and
pictures of those four contacts, and shows them too when the Kast icon is
pressed long.

A **web address** in a message (starting with `http://`, `https://` or
`www.`) is underlined. A tap on it names the site the address leads to, shows
the whole address and asks before opening it in your browser, or in another
app that takes such addresses, since the site then sees the phone's network
address; the same question offers to copy it. An address with a name and `@`
before the site, or with hidden or direction-changing characters, is not made
a link. With Settings → **Open links
with a tap** off, addresses are plain text and the message's menu has an
**Open link** entry for each, which asks the same question.

Reactions and replies need the app to be connected, and an app from before
they existed does not understand them: it shows an answer as an ordinary
message, ignores a reaction in a conversation, and shows an empty message for
a reaction in a group or under extra encryption.

Public keys for extra encryption and invitations to groups appear as centred
notices, not as messages. An invitation has **Join** and **Decline** in the
inviter's conversation: nothing of the group is made until you join, and
declining tells nobody. Pictures keep their own proportions, within a maximum
width and height.

The paperclip beside the message field sends a photo taken on the spot
(**Camera**), a **picture** or a **file**. A
picture goes as its pixels alone, without location or camera data (not yet
verified on real camera output); a file goes unchanged. A
file of up to 8 MB travels like a picture, encrypted under a key of its own, and
is shown with its name and size; tapping a received file saves it to
Downloads/Kast.

While the message field is empty, the button to its right is a microphone.
Tap it to record a **voice message**: the field becomes a timer with a bar
that moves with your voice. The bin discards the recording, the arrow sends
it. A recording ends by itself after five minutes, and is discarded if you
leave the app or a call begins. A voice message travels like a file, at about
120 kB a minute, and is played from its bubble; drag the dot to move within
it. The Linux client and older versions of the app receive it as a sound
file. The first time, Android asks whether Kast may use the microphone.

Settings → **Theme** chooses light, dark, or the same as the phone, which is
how it starts.

Settings → **Your profile** sets the name and picture your contacts see. They
are sent to each contact inside the encrypted conversation; a contact keeps the
name they gave you unless they choose yours from the contact details.

The members of a group are shown under names given by whoever invited them, which
nothing checks, and the details say so. Only a member shown with a contact's
picture or colours is known to be that contact.

In a group's details, the creator can make a member an **admin**, and the
creator and the admins can invite people and **remove a member**. The removed
person keeps what they already received. Each of the others then goes on with
new keys that they are not given, as soon as that member's app has seen the
removal; what is written after that they cannot read. The same happens when
someone **leaves**, which is what deleting a group does for a member. A
notice in the conversation says when it happened.

New messages slide in, the picture in the header grows into the details page,
and status lines cross-fade.

## Privacy and security

Contact details → **Extra encryption** adds a second layer for that
contact: a shared secret, post-quantum keys (ML-KEM-768) or OpenPGP keys. The
page shows your public key and its fingerprint, sends or copies it, and takes
the contact's key from a message they sent or from the clipboard. Messages
protected by the layer carry a small lock beside their time; one that arrives
without it is marked "Not protected by the extra encryption" (a message that
is itself a public key excepted), and the message field stays disabled until
the layer is fully set up. Replacing a key that is set, or turning the layer
off or changing its kind, asks first. Your OpenPGP key is
created or imported under Settings → **OpenPGP key**.

Settings → **Privacy and security** also offers **Hide message text in
notifications**, **Suggest contacts when sharing** and **Block
screenshots**. With message text hidden, a group's notification is titled
"Group". Conversations and keys are stored
encrypted with a key held by the Android Keystore, and the app is left out of
Android backups and device transfers. If the Keystore fails, so that the
profile is stored unencrypted or cannot be saved, Settings says so. A copied
invite code is marked as sensitive and cleared from the clipboard after a
minute. Settings → **Write a debug log** (off by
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

## Backup

Settings → **Backup** saves everything on the phone into one encrypted file,
and restores such a file.

- **Save a backup** asks for a passphrase, twice, of twelve characters or
  more (an older backup with a shorter one still opens), and writes `kast-<date>-<time>.kastbackup` into Downloads, in the
  folder Kast. Copy it off the phone. With **Include pictures and files** off
  the file holds conversations, contacts, keys, settings and profile pictures
  only; the page says how large it will be either way.
- **Restore a backup** lets you choose the file, asks for its passphrase, and
  replaces what is on the phone, after asking if there is anything to
  replace. A wrong passphrase or a damaged file changes nothing.
- The passphrase cannot be recovered, and whoever has the file and the
  passphrase can read your conversations and write as you.
- Use a backup on one phone at a time: two phones writing as you would
  overwrite each other's messages.
- After a restore, what you received since the backup is fetched again as far
  as the network still holds it; what you sent since then is not shown on
  your side; a group whose members changed since may need a new invitation.

## Data usage

Settings → **Data usage** shows what Kast has sent and received: today, the
last 7, 30 and 90 days, and the last week day by day. Each total says how much
was received and sent, how much went over a metered network, and how much
went while a personal relay was in use.

The figures are Android's own count for the app, so they cover everything:
messages, pictures, files, calls and the traffic of the Veilid network itself,
on Wi-Fi and on mobile data. The app reads the counters every half minute
while it runs and keeps the difference per day, on the phone only. What the
app used before this page existed is not in it. **Reset the count** starts
again from zero.

## Passing the app on

Settings → **Share Kast** hands the app's own installation file to another
phone with no internet: **Share the app** opens Android's share sheet (Quick
Share, Bluetooth and so on), **Save to Downloads** writes
`kast-<version>.apk` into Downloads, in the folder Kast, to copy by cable or
memory card. It is the app exactly as installed, with nothing of yours in it.
The page then says how to install it on the other phone, and how to check it.

It shows two numbers: the SHA-256 of the file and the SHA-256 of the
certificate the app is signed with (the one `apksigner verify --print-certs`
prints).

- The check that counts is made before installing, on a computer:
  `sha256sum kast-<version>.apk` must give the first number, and the one
  published with the release. Android has no tool of its own for this.
- Without a computer, the two phones' Share Kast pages can be compared after
  installing. Equal numbers mean the file arrived whole and is the same
  build. They prove nothing against a file replaced on purpose, since a
  forged app can show whatever it likes.
- Over a Kast that is already installed, Android refuses a file signed with
  another certificate.

A Kast installed in several parts, as stores do with app bundles, cannot be
shared this way, and the page says so. The file installs on phones of the
same kind as the build: 64-bit ARM for the builds that are distributed.

## Personal relay

Settings → **Personal relay** moves the phone's connection to a server of
yours. Enter the relay's address and its setup key; the app opens an account
there and from then on reaches the Veilid network through it.

- The phone keeps one light connection to the relay, where it used to run a
  whole Veilid node. Connecting takes a second or two, where joining Veilid
  took up to a minute.
- The app stays connected to the relay at all times: on screen, closed, and
  on metered networks. In the background that costs a few bytes every four
  minutes, and Android shows a notification while the connection is kept.
- The **Online** switch, **Receive while closed** and **Metered networks**
  are about the phone joining Veilid itself. With a relay they are not shown
  and not applied; Settings shows whether the relay is connected in their
  place. The choices are kept and apply again when the relay is removed.
- That entry is a switch: off pauses the relay. The phone then joins Veilid
  itself, as if no relay were set, and the three settings above show and
  apply again. The account on the relay is kept, and so are the channels
  with contacts for pictures, files and calls, which still need the relay to
  be reachable. A contact's own relay is still only reached through yours,
  so that it does not learn this phone's address.
- If the relay stops answering, the app keeps trying for as long as it is
  not paused: after 10, 20, 40 seconds, then every minute while the app is
  on screen and up to every five minutes in the background. With the app
  closed, one notification says that the relay is not answering, and on the
  home page a banner offers **Pause relay**. Nothing
  falls back to Veilid by itself: that takes pausing the relay.
- While your phone is away, your relay answers for it. A contact who writes
  to you sees one tick and, with delivery details on, "held by their relay".
  A contact who opens your conversation sees "Away · their relay keeps
  messages for them" until your phone is back.
- The line under **Conversations** says "Connected via your relay" while it
  is in use.
- If the relay cannot be reached, that line turns red and says "Relay not
  reachable", a banner on the list names the relay and leads to its page, and
  a strip at the top of each chat says the same. The app keeps trying, at
  most a minute apart. Nothing is sent or received meanwhile: the app does
  not go back to Veilid by itself.
- **Stop using it** on the same page returns the phone to Veilid.

The page says what a relay can and cannot see. In short: not your messages,
pictures, files or calls, with one contact or in a group; but who you talk
to and when. See [RELAY.md](RELAY.md) for more and for how
to run one.

Your relay can also carry pictures, files and calls with a contact, once
you offer it to them: Contact details → **Relay** → **Offer your relay**.
The same page shows where that stands, lets you answer a contact's offer,
and stop using a relay with them. A contact's offer is answered there, also
with a personal relay of your own, unless your phone reaches their relay
through Tor. Over plain HTTP to an address outside the local network, setting
up a relay asks before the setup key is sent. An offer tells the contact your
relay's address, so it is not made for you; **Offer it to every contact** on the
Personal relay page does it for all present and future contacts at once.

Some builds of the app carry the relay program itself, for Windows or Linux.
The Personal relay page then ends with **Get the relay program**: each one
listed is saved to Downloads, in the folder Kast, to copy to the computer
that will run it; its instructions are inside. Under each is its SHA-256, with
a button to copy it, and the page says which command prints the same number on
the computer. A build that carries none
does not show this.

## Voice calls

With a contact who shares a relay with you, a phone button appears at
the top of the conversation. Tapping it rings their phone for 45 seconds.
The first time, Android asks whether Kast may use the microphone.

- The call screen shows who you are talking to, for how long, and the relay
  the sound goes through. **Mute** stops your microphone, **Speaker** switches
  between the earpiece and the loudspeaker, and held to the ear the screen
  goes dark.
- The arrow at the top of the call screen, or the back gesture, returns to
  your conversations while the call goes on: you can read and write during a
  call. A green bar at the top of every screen shows who you are talking to
  and for how long, and leads back to the call.
- A call goes on when you leave the app; a notification leads back to it.
- The conversation keeps a line for each call: how long it lasted, or that
  it was missed, declined or cancelled.
- A phone rings only while Kast is connected. With "only while open" and the
  app closed, the call is shown as missed the next time Kast connects.
- There are no group calls and no video.
