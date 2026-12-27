# The Linux client

`kast` is a command-line client that speaks the same protocol as the app. It
is useful on a computer, on a server, and for testing.

Build it with `cargo build`, then:

```
./target/debug/kast -p alice invite bob        # prints an invite code and its QR code
./target/debug/kast -p bob accept alice <code>
./target/debug/kast -p alice chat bob          # type lines to send; ctrl-c to quit
./target/debug/kast -p bob send alice "hello"  # send one message and exit
./target/debug/kast -p alice contacts
./target/debug/kast -p alice group-create team bob carol   # invite contacts to a new group
./target/debug/kast -p bob invitations                     # group invitations waiting for an answer
./target/debug/kast -p bob group-join alice team           # or group-decline alice team
./target/debug/kast -p alice chat team         # groups are opened by name, like contacts
./target/debug/kast -p alice group-invite team dave        # invite someone later on
./target/debug/kast -p alice group-admin team bob          # let bob invite and remove too; --off takes it back
./target/debug/kast -p bob group-remove team carol         # take carol out; for the creator and admins
./target/debug/kast -p alice send bob --picture cat.jpg   # over Veilid, or through the relay shared with bob
./target/debug/kast -p alice relay bob https://relay.example.org   # propose a relay to bob
./target/debug/kast -p bob relay alice accept             # or decline; `off` stops it, no argument shows it
./target/debug/kast -p alice send bob --file report.pdf   # any file up to 8 MiB, under its own name
./target/debug/kast -p alice unsend bob 12                # ask bob's client to remove your message #12
./target/debug/kast -p alice renew bob                    # agree on new keys, after putting alice's profile back from a copy
./target/debug/kast -p alice renew team                   # the same for a group
./target/debug/kast -p alice profile bob --as Alice --picture me.jpg   # tell bob your name and picture
```

Received pictures and files are saved under `<data-dir>/<profile>/media/`
(`.kast/<profile>/media/` by default) under random names, readable by you only
(mode 0600), and nothing is written over. A picture you send goes as the file
it is, with whatever metadata it holds. An attachment held by a web server the
sender chose is not fetched.

The Linux client does not make voice calls. While `chat` is running it
declines a call that comes in and says so. With extra encryption set, a call or
a reaction that arrives outside it is ignored.

A profile handles one conversation at a time, so a group invitation arrives
when the invited profile next runs `chat` with the inviter. No group is joined
until you say so: `invitations` lists what waits, under names made of letters,
digits, `-`, `_` and `.`, which `group-join` and `group-decline` take.
Declining tells nobody. Whoever invited someone learns of the answer in the
conversation with them: `chat <group>` closes the group for a moment now and
then to look there, or run `chat` with that contact. Until then the new member
cannot write in the group. Nobody else has to be online.

`contacts` shows who is in a group, and who is its creator or an admin. The
members who do not know the creator see the name given with `group-create --as`.

Commands that change a profile run one at a time (`profile.lock`): while
`chat` is open, `send` and other such commands on the same profile are refused.

Each message has a key of its own, and the profile moves on with every one.
A profile put back from an older copy is therefore behind: run `renew` for
each contact before anything else. It carries on from the message number the
network shows and agrees on new keys. Messages that had been read after the
copy was made cannot be read again, and are reported as unreadable. Do the
same for each group, with `renew <group>`: this client makes new keys, and each
of the others hands over theirs when they are next online. If someone was
removed or left after the copy was made, you went on in a record that the copy
does not know: ask to be removed and invited again.

A relay's address must be `http://` or `https://` with a host and no user name,
query or fragment. A relay a contact proposes waits for your `accept` or
`decline` beside the one in use; `relay <contact> off` stops the one in use,
and with only a proposal waiting declines it without contacting that server.

Text that a contact chose is printed with control and direction characters
written out as numbers. The directories the client makes for profiles are
closed to other users.

`-p` selects a profile. Each profile is a separate identity and Veilid node,
stored under `.kast/<profile>/`.

### Extra encryption

A second layer of encryption can be added per contact, on top of the standard
one. Both sides must set the same kind. [SECURITY.md](../SECURITY.md#extra-encryption)
describes what each kind adds.

```
kast -p alice extra bob                          # show the current setting
kast -p alice extra bob psk "a long passphrase"  # a secret both sides type in
kast -p alice extra bob mlkem                    # post-quantum: prints your ML-KEM-768 public key
kast -p alice extra bob mlkem <bob's public key> # ...then add the contact's key
kast -p alice extra bob mlkem --seed <base64>    # use your own key pair, given as its 64-byte seed
kast -p alice extra bob pgp <fingerprint>        # OpenPGP, to a key in your gpg keyring
kast -p alice extra bob off
```

With `pgp`, the client calls your own `gpg` to sign and encrypt each message, so
your keys stay in your keyring (`--signer` picks the signing key). The contact's
public key must be in the keyring, and is named by its full fingerprint. A
message is accepted only if it is encrypted to a key of yours and signed by
that fingerprint; expired or revoked keys and passphrase-encrypted messages are
refused, no key server is contacted, and at most 64 KiB of text (256 KiB
armored) is read.

A secret on a command line can be read by every user of the machine while the
command runs. Give `-` in its place, and it is read from standard input, or use
the environment:

| Secret | On the command line | Environment |
| --- | --- | --- |
| Invite code (`accept <name>`) | `-`, or left out | `KAST_INVITE` |
| Shared secret or other value of `extra` | `-` | `KAST_EXTRA_VALUE` |
| ML-KEM seed | `--seed -` | `KAST_MLKEM_SEED` |
| Relay setup key | `--setup-key -` | `KAST_RELAY_SETUP_KEY` |

`cargo test` runs the client's unit tests.
