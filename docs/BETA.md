# Trying the Kast beta

Thank you for trying Kast. This page is for you if someone gave you the app to
test. It says how to install it, what to try, what to expect, and what to
report.

Kast is a private messenger. It has no accounts and no servers: messages go
directly between phones, encrypted, over a peer-to-peer network called Veilid.
You do not give a phone number or an email address, and nobody can look you up.

## Before you start

- **It is a beta.** Things will break. Do not use it yet for anything that
  matters, and do not rely on it where your safety depends on it: nobody
  outside the project has reviewed its security.
- **Android only**, version 7 or newer.
- **It uses a lot of data while connected**: about 270 MB an hour. Out of the
  box it connects only while it is open, and asks before using mobile data.
  Wi-Fi is the comfortable way to test.
- **Messages arrive when you open the app**, not before, unless you change
  Settings → Receive while closed. There are no push notifications.

## Install

1. Open the file `kast-1.0.0-beta.2.apk` on your phone.
2. Android asks whether the app you opened it with (your browser, your
   messenger or your file manager) may install apps. Allow it for this once.
3. Install, then open Kast and follow the welcome screens.

A later beta installs over this one and keeps your conversations. Still, make
a backup first: Settings → Backup.

Someone who already has Kast can give it to you without the internet, from
Settings → Share Kast; that page also says how to check the file you
received.

## Your first conversation

1. One of you taps the button with a person and a plus at the top, chooses
   **Invite someone**, and types a name for the other.
2. The other taps the same button, chooses **Scan an invite**, and scans the
   code on the first phone. If you are not in the same room, send the code
   as text instead, and the other chooses **Paste an invite code**.
3. The first phone says when the other has joined. It has to have Kast open
   to notice.

To be sure nobody sits between you, open the contact's details and compare
the **safety code** on both phones. It must be the same.

## Things to try

- Text, a picture, a photo from the camera, a file, a voice message.
- Answer one message: drag it to the right, or press it long and choose
  Reply. Tap the quote in an answer.
- Press a message long: react with an emoji, copy, forward, save, share,
  delete for you or for everyone.
- Share something to Kast from another app.
- A group of three or more.
- Write to someone whose phone is off, and see it arrive when they return.
- Close the app for a day and come back.
- Settings → Theme, and the rest of the settings.
- A backup, and restoring it. On the same phone this needs the app removed
  first, so do it last.

## Known limits

- One phone per person. No iPhone version, no desktop app.
- Voice calls work only between two people who share a relay, a small server
  one of them runs. Without one there is no call button.
- Pictures and files are slow without a relay: a photo can take a minute.
- Groups hold 32 people at most and were tried with four. Their creator, and the
  admins the creator appoints, add and remove members.
- Reactions and replies need this version on both sides.

The full list is in the [README](../README.md#limits).

## What to report

Anything that surprised you. The most useful reports say:

- what you did, what you expected and what happened instead;
- the version: Settings → About, at the bottom;
- whether you were on Wi-Fi or mobile data, and whether the app was open on
  the other phone;
- for a crash or a message that never arrived: Settings → Activity log, then
  the copy button at the top. **Read the log before you send it**: it can
  name your contacts as you named them.

Send it to the person who gave you the app.
