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
./target/debug/kast -p alice chat team         # groups are opened by name, like contacts
./target/debug/kast -p alice group-remove team carol       # take carol out; the group moves to new keys
./target/debug/kast -p alice send bob --picture cat.jpg   # over Veilid, or through the relay shared with bob
./target/debug/kast -p alice relay bob https://relay.example.org   # propose a private relay to bob
./target/debug/kast -p bob relay alice accept             # or decline; `off` stops it, no argument shows it
./target/debug/kast -p alice send bob --file report.pdf   # any file up to 8 MiB, under its own name
./target/debug/kast -p alice unsend bob 12                # ask bob's client to remove your message #12
./target/debug/kast -p alice profile bob --as Alice --picture me.jpg   # tell bob your name and picture
```

Received pictures are saved under `.kast/<profile>/media/`.

The Linux client does not make voice calls. While `chat` is running it
declines a call that comes in and says so.

A profile handles one conversation at a time, so a group invitation is taken up
when the invited profile next runs `chat` with the inviter, and the creator
learns of it when it next runs `chat` with that contact.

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
public key must be in the keyring, and is named by its full fingerprint.

`cargo test` runs the client's unit tests.
