# Running a relay

A relay is a small server that does for a phone what a phone does badly:

- **It stays on the Veilid network in your phone's place.** As your
  *personal relay* it runs the Veilid node, and your phone keeps one light
  connection to it at all times, also while the app is closed and on a
  metered network. The phone uses far less data and battery, and messages
  reach it at once.
- **It carries pictures, files and calls.** These are slow or impossible
  over Veilid. Between you and each contact the relay holds a *channel*:
  encrypted pictures and files wait there until they are fetched, and the
  sound of a call passes through.

You need a machine that is always on and reachable from the internet, and a
domain name for HTTPS. A relay uses what a Veilid node uses: a few hundred
megabytes of memory and a steady trickle of traffic. The channels add very
little.

## What a relay sees

**Through a channel** it cannot read what it holds: every blob is encrypted
on the sender's device with a key that travels only inside the conversation.
It does see the network addresses that connect to it, the size of each blob
and the times. It knows that two addresses share a channel, and when and for
how long they are in a [call](#voice-calls).

**As your personal relay** it sees much more, because it does your phone's
work on the network:

- It **cannot read** messages, pictures, files or calls, with one contact
  or in a group, nor a group's name or its members' names. Those are sealed
  on the phone with keys the relay is never given. (A group made before
  group keys existed is the exception, until it has moved to new keys.)
- It **sees** which conversations you have, when you write and receive and
  how much, your phone's network address, and each conversation's counters
  and routes.
- It **could** hold back, delay or drop what passes through it, write to
  your records (rubbish only: it cannot make a message your contacts' apps
  would accept, alone or in a group), and it knows when your phone is
  connected. In a conversation started through it, it could also put its own
  key in place of your contact's at first contact: comparing safety codes
  rules that out.

It writes none of this to its log, but whoever runs the machine could
record it. A personal relay is meant to be a machine you run yourself. Use
somebody else's only if you would trust them with all of the above. The
details are in [SECURITY.md](../SECURITY.md#personal-relay).

## Install

Build it from this repository:

```
cargo build --release -p kast-relay
sudo install target/release/kast-relay /usr/local/bin/
```

Make a setup key. Only people who know it can open an account or a
channel on your relay; without one, anybody who finds the relay can use its
storage, and nobody can open an account. This makes a random one, in a file
that only root can read from the moment it exists, and shows it (the key is
what follows the `=`):

```
sudo install -m 600 /dev/null /etc/kast-relay.env
echo "KAST_RELAY_SETUP_KEY=$(head -c 24 /dev/urandom | base64)" | sudo tee /etc/kast-relay.env >/dev/null
sudo cat /etc/kast-relay.env
```

The relay reads the key from its environment, which the service below fills
from that file. `--setup-key <key>` gives it on the command line instead,
where it stays in the shell's history and shows in the list of processes, to
every user of the machine: use it for a trial at most.

Run it as a service with [`relay/deploy/kast-relay.service`](../relay/deploy/kast-relay.service):

```
sudo cp relay/deploy/kast-relay.service /etc/systemd/system/
sudo systemctl enable --now kast-relay
```

A [`Dockerfile`](../relay/deploy/Dockerfile) is provided as an alternative;
its first lines say how to build and run it. The image is built from the top
of the repository with the crate versions `Cargo.lock` names, and the
container is given the setup key from the same file, with `--env-file`.

The relay's node joins the Veilid network when the relay starts, which
takes up to a minute; only then does the relay answer. The node keeps its
own data under `<dir>/node`.

## HTTPS

The relay speaks plain HTTP on `127.0.0.1:8787`. Put a web server in front
of it that adds HTTPS. **Do not expose it without HTTPS**: the secret that
protects a channel is sent with every request, and anyone who can read it
on the way can use that channel's storage, though still not read its
contents.

With [Caddy](https://caddyserver.com), which obtains certificates by itself,
[`relay/deploy/Caddyfile`](../relay/deploy/Caddyfile) is all that is needed.
With another web server, forward everything to `127.0.0.1:8787`, allow
request bodies of 9 MB, let a request take two minutes and a WebSocket
connection stay open for hours, send `Strict-Transport-Security` as the
Caddyfile does, and turn off its access log if you do not want addresses
recorded.

Check it from elsewhere:

```
curl https://relay.example.org/
{"kast_relay":1,"max_bytes":8388608,"ttl_days":30,"channel_bytes":268435456,"setup_key":true,"calls":true,"node":true}
```

## Using it

In the app: **Settings → Personal relay**. Enter the relay's address and its
setup key and tap **Use this relay**. The app opens an account on the relay,
leaves the Veilid network and reaches it through the relay from then on. The
setup key is used once and not kept.

Your relay can then carry pictures, files and calls with a contact, once
you offer it to them: Contact details → **Relay** → **Offer your relay**. An
offer tells that contact your relay's address, which is why the app does not
make it by itself. The switch **Offer it to every contact** on the Personal
relay page offers it to everyone, including contacts added later.

- A contact **without a relay** is asked whether they accept, because their
  phone will connect to your server and show it their network address.
  Nothing goes through your relay with them until they do.
- A contact **with a relay of their own** is asked too, because their relay
  would connect to yours and show it its address. Only if their phone reaches
  your relay through Tor is it not asked. Once they accept, their phone does
  not connect to your relay from its own address: their relay does, in its
  place, or their phone through Tor. Through relays, what you send
  each other travels phone → relay → relay → phone, and each relay sees the
  other relay's address, never the other person's phone. If both of you
  offer at once, the relay of whoever sent the invite is used for the
  channel.

To stop: **Settings → Personal relay → Stop using it**. The phone joins
Veilid itself again, and your contacts are told the relay has stopped.

The Linux client does not use a personal relay; it always joins Veilid
itself. It can still propose any relay to one contact, and answer an offer:

```
read -rs KAST_RELAY_SETUP_KEY; export KAST_RELAY_SETUP_KEY    # paste the relay's setup key
kast relay bob https://relay.example.org                       # propose
kast relay alice accept                                        # on the other side
kast relay bob                                                 # show the state
kast relay bob off                                             # stop, and delete the channel
```

The first line, for bash and zsh, takes the setup key without showing it and
puts it in the environment, where `kast relay` looks for it. `--setup-key
<key>` on the command line does the same and leaves the key in the shell's
history.

Each pair of contacts gets a channel of its own. Stopping a relay from
either side deletes the channel and everything in it.

## Tor

A relay sees the network address of every phone that connects to it. The
Android app carries a Tor client of its own, so that it can reach a relay
without showing that address. Nobody has to install anything else.

**Reaching relays through Tor.** In the app: **Settings → Reach relays
through Tor**. Every connection to a relay then goes through Tor: to your
personal relay, and to the relays of contacts. The relays see an address of
the Tor network in place of the phone's. Turn it on before you set up a
personal relay if that relay should never see the phone's address, because
opening the account is a connection too.

It costs speed. Tor starts when a relay is first needed, which takes from a
few seconds to a minute, and each connection takes longer to make. Messages
arrive a little later; pictures and files are slower; calls work, with a
delay that is easy to hear.

It hides the phone from relays, and nothing else. Without a personal relay
the phone still joins the Veilid network itself, and that network sees its
address as before. Whoever runs the network the phone is on can see that it
uses Tor, though not what for.

**A relay as a Tor hidden service.** A relay can be given an address that
ends in `.onion`. It then needs no domain name, no certificate and no port
open to the internet, and it never learns the address of anything that
connects to it.

The relay can do this by itself. Start it with `--onion`:

```
kast-relay --onion --dir /var/lib/kast-relay
```

It joins the Tor network with the Tor that is built into it
([Arti](https://arti.torproject.org), the Tor Project's Tor in Rust) and
prints its address, and then a line once it can be reached, a minute or so
after the first start:

```
hidden service: http://vgcjspjp….onion (being announced; this takes a minute or two)
hidden service: reachable through Tor
```

Started like this, the hidden service is the only way in. The relay does
not listen on the network at all: Tor hands it its connections on a port of
the machine itself, which the system chooses and nothing outside the machine
can reach. To have it answer at an ordinary address as well, say which with
`--listen`, for example `--listen 0.0.0.0:8787`, or `--listen
127.0.0.1:8787` behind a web server as above.

Under systemd, add `--onion` to `ExecStart` and read the address with
`journalctl -u kast-relay | grep onion`. The key behind the address is kept
in `<dir>/tor` (or `--onion-dir`), so the address stays the same from one
start to the next. Whoever has that directory can pass for your relay: keep
it as private as the setup key, and back it up if the address must survive
the machine. If Tor cannot be reached, the relay runs without
the hidden service and tries again every minute.

Arti is younger than the Tor most hidden services run on. To use that Tor
instead, leave `--onion` out, install Tor on the relay's machine and add to
`/etc/tor/torrc`:

```
HiddenServiceDir /var/lib/tor/kast-relay/
HiddenServicePort 80 127.0.0.1:8787
```

Restart Tor, and read the address it made:

```
sudo systemctl restart tor
sudo cat /var/lib/tor/kast-relay/hostname
```

Enter that address in the app as the relay's address. An `.onion` address is
always reached through Tor, whatever the setting above says, and over plain
HTTP: Tor itself encrypts the way there and makes sure that the relay that
answers is the one named. A relay can have both an HTTPS address and an
`.onion` address at once; the app uses the one it was given.

The relay's own Veilid node still joins Veilid from the machine's address.
A hidden service hides the machine from the people who use the relay, not
from the Veilid network.

**Offering a hidden-service relay to contacts** works like any other offer,
and what the contact needs depends on what they use:

- The **Android app**, from this version on, reaches it with its own Tor.
  The contact is asked whether they accept, and told that their address
  stays hidden. Older versions of the app cannot reach it: pictures and
  files with them keep going over Veilid, and calls fail.
- A contact with a **personal relay of their own** is not asked, since your
  relay sees no address of theirs. Their phone does not go through their
  relay for this, as it otherwise would: it connects to your hidden service itself, through
  its own Tor, which hides it just as well. Their relay needs nothing. The
  same holds for any relay of a contact once "Reach relays through Tor" is
  on: what goes through Tor goes straight from the phone.
- The **Linux client** needs a Tor on its machine, named in the environment:
  `KAST_TOR=127.0.0.1:9050 kast ...`.

## Limits

| Option | Default | Meaning |
| --- | --- | --- |
| `--max-mb` | 8 | Largest blob |
| `--ttl-days` | 30 | Blobs older than this are deleted |
| `--channel-mb` | 256 | Storage per channel |
| `--quota-mb` | 4096 | Storage in all |
| `--max-channels` | 1000 | Channels in all |
| `--threads` | 8 | Requests handled at once |
| `--max-connections` | 512 | Connections open at once, of every kind |
| `--max-calls` | 16 | Voice calls at once; 0 turns calls off |
| `--node-dir` | `<dir>/node` | Where the node keeps its data |
| `--max-accounts` | 4 | People who can use this as their personal relay |
| `--listen` | `0.0.0.0:8787` | Address and port to listen on. With `--onion` the default is none: the hidden service only |
| `--onion` | off | Be a Tor hidden service; see [Tor](#tor) |
| `--onion-dir` | `<dir>/tor` | Where Tor keeps its data and the service's key |

When storage is full the relay answers `507` and the app sends that
picture over Veilid instead.

The relay also holds every request to these:

- A request with a body must give its `Content-Length`. Any
  `Transfer-Encoding` is refused (`411` for chunked), so a proxy that sends
  bodies on chunked does not work. A body larger than its path allows is
  answered `413`.
- A head is limited to 16 KiB and 64 headers (`431`). A connection may be idle,
  or take to send a head, for 150 seconds; a body may stall for 30 seconds.
- A busy relay, or too many calls, answers `503`; a request to the node that
  takes too long to arrive, `408`.
- After ten wrong setup keys in a minute, counted for the whole relay, no setup
  key is looked at until the minute is over (`429`, also for the right one).
  Anyone who can reach the relay can therefore block new setups. Accounts and
  channels that exist are not affected.
- A call connection is closed after 60 seconds without a frame, and a frame is
  at most 1200 bytes. A channel has at most four connections that speak and
  four that listen, and an account four call connections passed on to other
  relays.

There is no limit per client: 512 idle connections can hold the relay for up to
150 seconds. It has not been load-tested, and the hidden service and the
Windows build have not been re-tested since these limits came in.

## Upgrading and backups

Stop the service, replace the binary, start it again. The data directory
holds nothing that cannot be lost: a blob that disappears is a picture one
person has to send again, and a node that starts afresh is told by each
phone what to open the next time it connects. There is no reason to back it
up. The one exception is `<dir>/tor` of a relay started with `--onion`: it
holds the key of its `.onion` address, and without it the relay gets a new
address, which every phone and contact then has to be given.

## How a personal relay works

The phone still creates every key and seals every message itself; it only
no longer talks to the Veilid network. Each thing it would have asked of
its own Veilid library it asks of the relay instead, and the relay's node
does it:

```
PUT    /a/<account>              open an account (needs the setup key)
DELETE /a/<account>              close it; the node forgets what it held
POST   /a/<account>/node         one operation: open, create, get, set, watch,
                                 flush, close, delete, route_new, route_import,
                                 route_release, call, reply, state
GET    /a/<account>/node/down    WebSocket: what the network sends the phone
ANY    /a/<account>/via/<relay>/c/...   passed on to another relay's channel
```

An account is named by the SHA-256 of a random 32-byte secret that the phone
makes and sends as `Authorization: Bearer <secret>` with every request, the
same way a channel is.

- **Operations** carry what the phone's Veilid library would have been
  given, as JSON, and answer what it would have answered. The relay notes
  which records and routes belong to which account. An account reaches only
  records it opened itself, writes only with the writer key it gave, and
  answers only calls passed to it. A record is held under one key by
  everybody and closed when the last account lets go. One limit remains: an
  account that knows a record's key can open it first under a wrong key, and
  the others cannot open it until that account closes it.
- **The listening connection** carries the updates Veilid gives an
  application: a value that changed, a message over a route, a route that
  died. When there is nothing to say the relay writes a heartbeat, every 30
  seconds while the app is on screen and every 4 minutes in the background,
  so that both ends notice a connection that died.
- **While the phone is away** the node keeps its records open and its route
  alive. It answers a message that arrives over the route with `held`, which
  tells the sender's app that the message waits and has not been read, and
  it notes which records changed. When the phone returns it is told, and
  reads only those. The message itself is always written to the record too,
  which is where the phone finds it.
- **Once a minute** the node compares what the network holds with what it
  has fetched for each record a phone watches, because Veilid's own change
  notices are best-effort.
- **Requests for another relay** are passed on only if they name a channel
  on a Kast relay, never an address inside the relay's own network, a reserved
  one or one that carries such an address inside it, and
  never a Tor hidden service, which the app reaches itself. The
  channel's secret travels in `X-Kast-Auth`.

If the relay restarts, the node starts empty and each phone opens its
conversations again when it reconnects. If the relay cannot be reached, the
app keeps trying and says so; nothing is sent or received meanwhile. It does
not fall back to joining Veilid by itself: that would use the data the relay
was meant to save without the user knowing.

## Voice calls

Two contacts who share a relay can call each other from the Android app: a
phone button appears at the top of their conversation. Calls are between two
people, sound only.

The call is announced, answered and ended with ordinary Kast messages, which
travel over Veilid like any other. Only the sound goes through the relay.
Each phone opens two WebSocket connections on the pair's channel, one to send
and one to listen, and the relay passes the frames of one side to the other
unchanged:

```
GET /c/<channel>/call/<call id>/<side>/up      frames from this side
GET /c/<channel>/call/<call id>/<side>/down    frames for this side
```

Both need the channel's secret, like every other request.

The sound is encrypted on the phone with a key made for that call, which the
caller sends inside the conversation. The relay cannot listen. During a call
it sees the two addresses, when the call starts and ends, and a steady stream
of frames of one size in each direction: the frames have a constant size on
purpose, because the size of variable ones gives away what is being said.

A call uses about 5 kB per second in each direction, or 18 MB per hour each
way. The relay keeps nothing of it. `--max-calls` (default 16) limits how
many run at once; `--max-calls 0` turns calls off in both directions, and the
app then says so.

Calls need the WebSocket upgrade to reach the relay. Caddy passes it without
further settings. With nginx, add to the `location` that forwards to the
relay:

```
proxy_http_version 1.1;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
proxy_read_timeout 1h;
```

The Linux client does not make calls. It declines one that comes in, so that
the caller is not left ringing.
