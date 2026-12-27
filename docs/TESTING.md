# What has been tested

Kast is tested by hand against the real Veilid network, with one phone and
several profiles of the Linux client. Every figure below is from a single run
unless it says otherwise: indicative, not a benchmark. Unit tests cover the
parts that need no network (`cargo test --workspace`, `flutter test`).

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
| Group created on Linux, phone invited | Phone joined by itself (an invitation now waits for Join); messages exchanged both ways |
| Group created on the phone with two Linux contacts | Both joined; all three exchanged messages |
| Group delivery delay | 5 to 30 seconds: change notifications are not always delivered, and polling runs every 20 seconds |
| Hide when I'm online | Linux contact saw no route; its message reached the phone through the DHT in about 5 seconds |

### Pictures

Single runs. The rows about a server were measured with an earlier server
that anyone could upload to, which the private relay replaced.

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

### Private relay

Single runs, with the relay on the Linux machine and the phone reaching it
through a tunnel over adb, so over plain HTTP.

| Scenario | Result |
|---|---|
| Relay alone | Channel creation refused without the setup key (403); wrong secret refused (403); no secret refused (401); upload and fetch identical; channel quota refused (507); blob and channel deletion; unknown channel and path traversal 404 |
| Linux to Linux | Proposal refused by the relay without the setup key; proposed, shown as a question on the other side, accepted; a 500 kB picture and a 48 kB file went through the relay and arrived identical; stopping removed the channel |
| Linux proposes, phone accepts | The phone showed the question in the contact's details; after accepting, a picture sent from Linux was fetched and shown without a tap |
| Phone to Linux through the relay | An 81 kB file picked in the system file chooser arrived identical |
| Phone stops the relay | The channel was removed from the relay and the Linux side was told |
| Phone proposes, Linux accepts | Channel opened with the setup key typed on the phone; shown as in use after Linux accepted; stopping from Linux was shown on the phone |

Not tested: a relay behind HTTPS, a relay that becomes unreachable after
being accepted, and deleting a relayed picture for everyone.

### Moving a group when a member is removed

Single runs.

| Scenario | Result |
|---|---|
| Three Linux profiles, creator removes one | The remaining member followed; both exchanged messages on the new records; the removed profile, still reading the old records, saw neither |
| Created on Linux, phone a member, another member removed | The phone showed "removed" and "moved to new keys" notices, followed by itself, and exchanged messages both ways; the removed profile saw nothing new |
| Created on the phone, one of two Linux members removed in the group's details | The remaining member followed; messages both ways; a message the removed member wrote just before removal still arrived; the removed profile saw nothing after |

| Created on the phone with an emulator and a Linux member; the emulator's app deletes the group | The phone showed "left the group" and "moved to new keys" within seconds; the Linux member followed and messages went both ways on the new records |

Not tested: a member who is offline for a long time during a move, two
moves in a row, and groups of more than three.

### Group keys

Single runs, on one build of each client.

| Scenario | Result |
|---|---|
| Three Linux profiles in a new group | Messages and the sealed member list were read by the members; a copy of a member's profile with the key taken out reported "not sealed with a key of this group" and showed nothing |
| Linux creator removes a member | The remaining member followed to the new key and read what came after; the removed profile was told it was removed and received nothing more |
| Group created on the emulator, with the phone (through a personal relay) and a Linux profile | All three joined; each one's message was read by the other two |
| The emulator's creator removes the Linux member in the group's details | The phone followed by itself and read a message sent after the move; the Linux profile was told it was removed and did not receive that message |
| Groups created before group keys, opened by their creator's new build | Three groups on the phone moved to keyed records by themselves |

Not tested: a member of an older group following that automatic move (the
groups above had no reachable member on a new build); a member on an older
build, which cannot read a keyed group at all; a picture, a file or a voice
message in a keyed group; the group's picture; more than one move in a row
on the app, and so the limit of four older keys; a member offline during a
move. Known and not fixed in the Linux client: a member who follows a move
before reading the creator's last messages in the old records does not get
them.

### Two copies of the app

Single runs, between a phone (Android 17, arm64) and an emulator (Android 14,
x86_64) on the same network as each other but reaching Veilid separately.

| Scenario | Result |
|---|---|
| Invite shown as a QR code on the phone, its text entered on the emulator | Joined; both showed the other as online; the safety codes were identical |
| A message each way, both apps open | Shown on the other side within about 3 s |
| Three messages to an app that was closed | Shown 12 s after it was opened again |
| A picture each way, over Veilid | Shown on the other side after 7 s to 15 s |
| Post-quantum keys exchanged with "Send in this chat" and "Use the key they sent" | Both sides showed the same two fingerprints; later messages carried the lock on both |
| A group with both apps and a Linux member | Both apps showed each other's messages |

This run found that a message read after its recipient had been away kept a
single tick; that is fixed. Not investigated: the phone still showed the
emulator as online 25 s after its app was force-stopped.

### Voice calls

Single runs between the same phone and emulator, with the relay on a
development machine that both reached through a forwarded port, so over
plain HTTP and with more delay than a real relay would add. Nobody listened:
the checks are the apps' own counts of frames and loudness.

| Scenario | Result |
|---|---|
| Relay alone, two simulated sides | Wrong secret refused (403); 200 frames arrived in order on the other side only |
| Emulator calls the phone, answered | Rang within about 6 s; both showed a running clock for a minute; mute and speaker switched; the call went on under a foreground service of type microphone; hanging up ended it on both and released the audio mode |
| Phone calls the emulator, answered, 27 s | Each side sent about 1,350 frames and received and played 97% or more of the other's; the loudness measured at one microphone matched what the other side played |
| Declined | "You declined a call" on one side, "… declined the call" on the other |
| Given up before the answer | "Call cancelled" on the caller, "Missed call" on the other |
| Relay unreachable after the answer | Both sides showed "Call failed: the relay could not be reached" once the attempts ran out |
| Phone calls the Linux client | Declined at once, and the phone said so |

Both rooms were silent, so these runs show that sound is captured, encoded,
encrypted, carried, decoded and played, not what a voice sounds like. Not
tested: speech quality and echo, a headset or Bluetooth, a call left to ring
out, a call arriving while the app is in the background or during another
call, a relay behind HTTPS, a poor network, and calls longer than a minute.

### Personal relay

Single runs. The relay ran on a development machine with `--node`, and the
emulator (Android 14, x86_64) was its only account holder, reaching it over
plain HTTP through a forwarded port. The phone (Android 17, arm64) stayed on
Veilid directly and played the contact; a Linux client played a second
contact with a relay of its own.

| Scenario | Result |
|---|---|
| Relay's node alone, driven by a script | Account refused without the setup key (403) and with a wrong secret (403); a record created, written, read back and watched; a route made; heartbeats arrived |
| Relay to relay, three relays driven by a script | A 300 kB blob put through one relay was identical when fetched from the other; wrong secrets refused (403); a relay without `--allow-private-relays` refused a private address (403); 200 call frames each way arrived in order |
| "Use this relay" in the app | Account opened; the list said "Connected via your relay"; conversations opened through it in about a second |
| A message each way with the phone | Shown on the other side within a few seconds; two ticks |
| The emulator's app off the screen, "Only when Kast is open" | The phone showed "Away · their relay keeps messages for them"; the message was there when the app was opened again |
| The same with "Stay connected" | Notified on the emulator within seconds while the app was closed |
| Relay stopped, then started again | Red "Relay not reachable" and the banner within a minute; "Connected via your relay" again 22 s after the restart, conversations reopened |
| Offer to one contact, accepted on the phone | A 270 kB file went through the relay; a call rang, was answered, and ran for a minute and a half |
| A contact on Linux proposes a channel on its own relay | Accepted without asking (the app now asks); a 200 kB file arrived through both relays (the emulator had no other path to the second one) |
| A new contact joined from a pasted invite while on the relay | Joined; the safety code appeared on the Linux side |
| "Stop using it" | Back on Veilid in about 15 s; the account was gone from the relay; the phone showed "Emu stopped using the private relay" and lost its call button |

These runs found that the relay and the app disagreed on the spelling of
field names, so that no conversation opened through a relay, and that the
notice of a stopped relay was sent through the relay as its account was being
closed and never arrived. Both are fixed, and the rows above are from after.

Not tested: a phone's long-lived profile on a relay (the phone here stayed on
Veilid throughout); a call or picture between two phones that both use a
relay, which is covered only by the script; a relay behind HTTPS and on a
real server; the systemd unit with `--node`; more than one account on a
relay; several days of use, and a phone away for more than an hour; groups
through a relay beyond opening them; the 20-minute background check through
a relay; "Offer it to every contact".

### Always connected to a relay, and pausing it

Single runs.

| Scenario | Result |
|---|---|
| A phone on a personal relay, app in the background | The keep-alive service ran; a message from a contact was notified within 10 s |
| Settings with a relay in use | One switch for the relay in place of Online, "Receive while closed" and "Metered networks" |
| Pause from Settings on that phone | The three settings came back with their earlier values; connected to Veilid directly after 20 s; "Connected · relay paused" |
| Resume on that phone | "Connected via your relay" again within about half a minute |
| Emulator on a local relay; the relay is stopped | The banner with "Pause relay" after 20 s; pressed, connected directly after 10 s |
| "Stop using it" while paused and the relay down | Back to no relay, earlier settings shown |

Not tested either, and new: a call to a contact who has not accepted the
relay (the "no relay" answer that ends it), and the notice a phone sends
when it has to accept a relay again.

Not tested: the notification for a relay that stops answering while the app
is closed, and the slower retries there; a metered network with a relay; a
message, picture or call while paused; a contact's relay reached through
ours while ours is paused; a restart of the app while paused.

### Search, the call bar, data usage

On the emulator. Search for part of a name listed the conversation; a word
listed four messages with the word in bold; a word nobody wrote said so.
During a call, "Back to conversations" left the call running under a green
bar with the name and the clock; conversations and settings opened under it,
and tapping it returned to the call. Settings → Data usage showed 3.7 MB for
the day after a few minutes of use, split into received and sent, with one
bar in the week; the accounting itself is covered by unit tests, and no run
has yet spanned a midnight or a restart of the phone.

### Backup and the first start

Single runs on the emulator, with the phone as the contact. The container
format has unit tests of its own (a file cut short, pieces reordered, a
changed byte, a wrong key); these runs are of the app as a whole.

| Scenario | Result |
|---|---|
| A passphrase of five characters | Refused: "At least 8 characters" (the minimum is now 12) |
| Save a backup with pictures and files, two conversations | A 592 kB file in Downloads/Kast, beginning with `KASTBAK1` and with no readable name, key or text in it |
| One message each way after the backup, then the app's data cleared | The welcome appeared on the next start |
| "Restore from a backup" on the welcome, wrong passphrase | Nothing changed; the welcome stayed |
| The same with the right passphrase | Both conversations back with their history and five pictures and files; the message received after the backup was fetched again; the log said "sent since the backup: 1; carrying on from #23" |
| A message each way after the restore, in a conversation with post-quantum extra encryption | Arrived on the other side, in order after the earlier ones, still under the extra layer |
| The data cleared and the same backup restored again half an hour later | The three messages received since were fetched again; the next one sent arrived |
| The phone, updated over an existing profile | Opened on its conversations, without the welcome |

As documented, the message the emulator had sent between the backup and the
restore was no longer shown on its own side.

Not tested: restoring on a different device from the one that made the
backup; a backup of hundreds of megabytes; a group or a personal relay
across a restore; a
restore over existing conversations ("Replace what is on this phone?"); a
backup made weeks earlier, after its records' messages have been overwritten
several times; the same backup on two phones.

### Voice messages and the QR scanner

Emulator (Android 14, x86_64) to the phone, in a one-to-one conversation.
The emulator's microphone was silent; nobody listened to anything.

| Step | Result |
| --- | --- |
| Record 11 s on the emulator and send | The timer ran, the message was sent and shown as delivered |
| Play, pause and play to the end on the emulator | The bubble followed: position, pause, back to the start with the length |
| The same message on the phone | Listed as "Voice message", fetched by itself, shown with its length and a play button |
| Open "Scan an invite" on the emulator | The camera permission was asked, the camera opened, and was released on leaving |

Not tested: how a voice message sounds; playing one on the phone; one of
several minutes; whether this one travelled through a relay or over Veilid
(the other path is untried either way); in a group; to the Linux client; discarding a recording; the five-minute limit; leaving the app
or receiving a call while recording; Android below 10, where AAC replaces
Opus. The ZXing scanner has not read a code yet, and its message for a
refused camera permission has not been seen.

### A relay that is a hidden service by itself

Single runs, on a development machine (Linux x86-64), with a debug build
started with `--onion --listen 127.0.0.1:18787`. A separate Tor (the Tor
Project's, as a client only) on the same machine played the phone, with
`curl` through its SOCKS port.

| Scenario | Result |
| --- | --- |
| First start | The address was printed, and "reachable through Tor" within 45 s of starting |
| `GET /` at the `.onion` address through the other Tor | The relay's limits, in 0.6 to 1.9 s |
| The same on port 8787 of the `.onion` address | No connection: only port 80 is served |
| A channel created, a 3 MB blob left and fetched back | Identical; 18 s up, 22 s down |
| An account opened and its listening WebSocket | Upgraded, and held open for the 45 s it was watched |
| The relay stopped and started again | The same address, reachable again 21 s after starting |
| Started with `--onion` and no `--listen` | Said "not listening on the network, a hidden service only"; its one HTTP port was on `127.0.0.1`, chosen by the system; nothing on port 8787; the `.onion` address answered through the other Tor |

Not tested: the Android app or the Linux client with such a relay (only
`curl`); a call; a start with Tor unreachable, and what follows when it
comes back; days of running; the Windows build running; the service under
systemd with the unit's restrictions.

### Relays through Tor

Single runs. A relay ran on a development machine behind a Tor hidden
service, made by a Tor daemon started for the test. The emulator (Android
14, x86_64) used it as its personal relay; a Linux client played the
contact, with `KAST_TOR` pointing at the same daemon.

| Scenario | Result |
| --- | --- |
| The relay's `.onion` address fetched through Tor from the same machine | Answered with the relay's limits |
| "Use this relay" on the emulator with the `.onion` address | Tor started inside the app; the account was opened; "Connected via your relay · Tor" about 20 s after a cold start of the app |
| A message each way with the Linux contact | Arrived within seconds; the one from the emulator 2.8 s after sending |
| "Offer your relay" to the Linux contact, accepted there | The channel was created on the hidden service |
| A 270 kB file from the Linux client without `KAST_TOR` | Refused with the reason, and sent over Veilid instead |
| The same with `KAST_TOR` | Left with the relay; saved on the emulator, identical to the original |
| With that personal relay in use, the Linux contact proposes a relay that is a second hidden service | Accepted without asking, with the notice that this phone reaches it over Tor; a 203 kB file left there by the Linux client was saved on the emulator, identical. The emulator's own relay had no Tor, so the phone went there itself |
| Settings → Reach relays through Tor | Showed "Tor is connected." |
| "Stop using it" | Back on Veilid; the account was gone from the relay |

This run found that a WebSocket address without a port reached Tor as port
0, so that the account opened and the listening connection then failed. It
is fixed, with a test, and the rows above are from after.

Not tested: "Reach relays through Tor" with a relay that is not a hidden
service, which goes through a Tor exit and HTTPS (tried only against a
stand-in for Tor); a call through Tor; a file sent from the app to a
contact's hidden-service relay (only fetched from one); a physical phone; Tor in the background, overnight, across a change of
network, or on a metered network; how much data Tor's first start uses; a
contact's Android app accepting a hidden-service relay; an older app offered
one; the 32-bit ARM build.

### The relay program for Windows

Cross-compiled on Linux for `x86_64-pc-windows-gnu`. The program needs only
libraries that are part of Windows. On the emulator, Settings → Personal
relay listed "Windows (x86-64)" and saved a zip to Downloads/Kast that was
byte for byte the one built.

The program was then run on one Windows machine, and a phone on the same
network used it as its personal relay, calls included. Not tested: the rest
of what its instructions say; saving it on the phone; what an antivirus or
SmartScreen makes of an unsigned program.

That was the program before it carried Tor. The one with `--onion` has been
built (the zip grew from 15.8 MB to 22.8 MB) but never run on Windows, with
or without that option.

### The relay programs for Linux

Built on Linux x86-64 with `cargo-zigbuild` against glibc 2.31, for x86-64
and for 64-bit ARM; both ask for glibc 2.30 at most, where a plain build on
Debian 13 asked for 2.38.

The x86-64 package was unpacked on the build machine (Debian 13) and the
program started from it: its node joined the Veilid network and it answered
on its port. Not tested: a phone using it as its relay; `--onion`; the
systemd unit that is in the package; a system as old as glibc 2.31.

The ARM64 program has never been run, on anything.

An app built with the three packages (its APK for x86-64 grew to 127 MB)
listed Windows (x86-64), Linux (x86-64) and Linux (ARM64) under Settings →
Personal relay on the emulator, and saved each to Downloads/Kast byte for
byte as built.

### Share Kast

On the Pixel, with a release build for 64-bit ARM: Settings → Share Kast
showed the SHA-256 that `sha256sum` gives for the APK that was installed, and
the certificate's SHA-256 that `apksigner verify --print-certs` gives. "Save
to Downloads" wrote `Downloads/Kast/kast-1.0.0-beta.1.apk`, byte for byte the
APK. "Share the app" opened Android's share sheet with that file.

Not tested: sending it to a second phone and installing it there; what Play
Protect says on that phone; an app installed from a store in several parts
(the page's refusal is covered by a screen test only); Android 9 and older,
where saving to Downloads is not offered by the system call used.

### Signed headers and invites of the second kind

On the public Veilid network on 2026-12-26, with the Linux client on this
branch and a release build of the app for x86-64 on the emulator.

| Test | Result |
|---|---|
| The Linux client's end-to-end script: two fresh profiles, 21 network steps | Passed; each profile stored the other's record as the one it reads, and a count from the other's signed header |
| A third profile accepts the invite the script had used | Refused: "this invite was already used" |
| Invite made in the app, accepted by the Linux client, a message each way | Joined; both messages arrived; the client was confirmed as the invited side |
| Invite made by the Linux client, typed into the app, a message each way | Joined; both messages arrived |
| The emulator's existing profile, made with 1.0.0-beta.1, opened by this build | Its conversations were listed as before |
| Group made by the Linux client, joined in the app, a message each way | Both arrived; the client stored a count from the app's header, whose sealed part vouches for its open part |

Not tested: a forged or replayed header on the network, a group header whose
open part was changed, and an announcement made without the invite's secret (only the reading of each is covered by
unit tests); a conversation started with 1.0.0-beta.1 exchanging messages
after one side or both update; either kind through a personal relay; a
restore from a backup of a conversation with two records; the losing side of
two phones racing to use one invite code, in the app.

### Keys that change

On the public Veilid network on 2026-12-27, with the Linux client and a
release build of the app for x86-64 on the emulator. Single runs.

| Test | Result |
|---|---|
| Linux to Linux: invite, accept, three messages one way and two the other | All arrived in order; direct delivery failed at first, because the keys left no room for the route in the header. The limit was corrected, and the rows below are from after |
| The same profiles, a message each way | One over the direct route, one through the DHT |
| A Linux profile put back from an older copy, then `renew` | Refused at first, since the contact had confirmed more than the copy knew of. After the fix it carried on from the right number and agreed on new keys; a message each way arrived directly. The two messages read since the copy was made were reported as unreadable |
| Invite made by the Linux client, typed into the app | The first attempt, seconds after the app had started, did not join, and its message was not seen; the second joined within 4 s |
| App and Linux client, three messages each way, the app stopped and started in between | All six arrived in order |
| Conversations made by an earlier version, opened by this build | History shown, with "start again with a new invite"; nothing can be written |

Not tested on the network: restoring a backup in the app, both sides starting
a session at once, the change through a personal relay, and calls (the first
two are covered by tests over a stand-in for the network); a real phone; any
use longer than a few minutes; reading the keys out of a real profile.

### Groups without a fixed centre

On the public Veilid network on 2026-12-28, with three Linux profiles (Ann, who
made the group, Ben and Dee) and a release build of the app for x86-64 on the emulator. Single runs.

| Test | Result |
|---|---|
| Ann makes a group, Ben joins, a message each way | Both arrived, 2 to 3 s after sending |
| Ann makes Ben an admin and goes offline; Ben invites Dee | Dee joined and was let in; Dee and Ben wrote to each other without Ann. When Ann came back, their client found Dee and read both messages |
| Ann invites the app | It joined, read the others and was read by them |
| Ben removes Dee while Ann is offline | Ben and the app each went on in a new record, Ann when they came back, and all three read each other. Dee's client said it had been removed and showed nothing written afterwards |
| Ann's profile put back from an older copy, then `renew` | The first attempt failed silently: the network held newer values than the copy, and the client did not notice that its writes were refused. Fixed, for one-to-one conversations too. Afterwards Ben and the app read what Ann wrote, and one message from the failed attempt was reported as unreadable |
| Ben's profile put back from a copy older than the removal | Refused, with the advice to be invited again |

Not tested on the network: the daily and hourly change of keys, a creator who
leaves, two admins acting at once, and restoring a backup in the app (all but
the hourly change are covered by tests over a stand-in for the network, with
up to twelve members); a group through a personal relay; a real phone; more
than four members; any use longer than an hour.

### Keys that change, in groups (earlier scheme)

These runs were made with a scheme in which the creator made all keys. It was
replaced the same day by the one above.


On the public Veilid network on 2026-12-28, with three Linux profiles (Ann, who
made the groups, Ben and Cal) and a release build of the app for x86-64 on the
emulator. Single runs.

| Test | Result |
|---|---|
| A group of two Linux profiles: create, join, a message each way | Both arrived, about 2 s after sending |
| A group of Ann and Ben, which Cal and then the app joined | Ben got the new keys each time without doing anything. All four read what was written after the last join; Cal and the app could not read what was written before they joined, as intended |
| Ben removed | Cal and the app followed to the new keys, and the three wrote to each other. Ben's client said it had been removed and showed nothing written afterwards. Ben did receive a message the app had written before the removal |
| Cal's client told of the move | It did not look for the new keys until `chat ann` was run. Changed so that it looks by itself; after a second removal it followed on opening the group |
| Ann's and Cal's profiles put back from older copies, then `renew team` on each | New keys were made and sent. Afterwards Ann, Cal and the app each wrote a message that the other two read. Messages exchanged between the copy and the renewal were reported as unreadable |
| Time for a Linux member to open a group with new keys | 13 to 35 s |

Not tested on the network: the daily change of keys; restoring a backup in the
app; a creator who stays away for long; a group through a personal relay; more
than four members; a real phone. The first two are covered by tests over a
stand-in for the network (the daily change with a shortened day).
