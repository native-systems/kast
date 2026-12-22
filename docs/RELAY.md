# Running a relay

A relay is a small server that does for a phone what a phone does badly:

- **It stays on the Veilid network in your phone's place.** As your
  *personal relay* it runs the Veilid node, and your phone keeps one light
  connection to it. The phone uses far less data and battery, and messages
  reach it at once, also in the background.
- **It carries pictures, files and calls.** These are slow or impossible
  over Veilid. Between you and each contact the relay holds a *channel*:
  encrypted pictures and files wait there until they are fetched, and the
  sound of a call passes through.

You need a machine that is always on and reachable from the internet, and a
domain name for HTTPS. For channels alone a relay uses very little. With the
node it uses what a Veilid node uses: a few hundred megabytes of memory and
a steady trickle of traffic.

## What a relay sees

**Through a channel** it cannot read what it holds: every blob is encrypted
on the sender's device with a key that travels only inside the conversation.
It does see the network addresses that connect to it, the size of each blob
and the times. It knows that two addresses share a channel, and when and for
how long they are in a [call](#voice-calls).

**As your personal relay** it sees much more, because it does your phone's
work on the network:

- It **cannot read** messages, pictures, files or calls between you and one
  contact. Those are sealed on the phone with keys the relay is never given.
- It **can read** what is written in your groups and the names of their
  members: a group's records are protected only by Veilid's record
  encryption, and the relay holds those keys.
- It **sees** which conversations you have, when you write and receive and
  how much, your phone's network address, and each conversation's counters
  and routes.
- It **could** hold back, delay or drop what passes through it, write to
  your records (it could post in a group as you, though not in a one-to-one
  conversation, where every message is signed with a key it does not have),
  and it knows when your phone is connected.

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

Choose a setup key. Only people who know it can open an account or a
channel on your relay; without one, anybody who finds the relay can use its
storage, and the node cannot be turned on at all.

```
head -c 24 /dev/urandom | base64 | sudo tee /etc/kast-relay.env >/dev/null
sudo sed -i 's/^/KAST_RELAY_SETUP_KEY=/' /etc/kast-relay.env
sudo chmod 600 /etc/kast-relay.env
```

Run it as a service with [`relay/deploy/kast-relay.service`](../relay/deploy/kast-relay.service):

```
sudo cp relay/deploy/kast-relay.service /etc/systemd/system/
sudo systemctl enable --now kast-relay
```

A [`Dockerfile`](../relay/deploy/Dockerfile) is provided as an alternative.

To make it a personal relay, add `--node` to the command the service runs.
The node then joins the Veilid network when the relay starts, which takes
up to a minute, and keeps its own data under `<dir>/node`.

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
connection stay open for hours, and turn off its access log if you do not
want addresses recorded.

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
- A contact **with a relay of their own** is not asked. Their phone never
  connects to your relay: their relay does, in their place. What you send
  each other travels phone → relay → relay → phone, and each relay sees the
  other relay's address, never the other person's phone. If both of you
  offer at once, the relay of whoever sent the invite is used for the
  channel.

To stop: **Settings → Personal relay → Stop using it**. The phone joins
Veilid itself again, and your contacts are told the relay has stopped.

The Linux client does not use a personal relay; it always joins Veilid
itself. It can still propose any relay to one contact, and answer an offer:

```
kast relay bob https://relay.example.org --setup-key <key>    # propose
kast relay alice accept                                        # on the other side
kast relay bob                                                 # show the state
kast relay bob off                                             # stop, and delete the channel
```

Each pair of contacts gets a channel of its own. Stopping a relay from
either side deletes the channel and everything in it.

## Limits

| Option | Default | Meaning |
| --- | --- | --- |
| `--max-mb` | 8 | Largest blob |
| `--ttl-days` | 30 | Blobs older than this are deleted |
| `--channel-mb` | 256 | Storage per channel |
| `--quota-mb` | 4096 | Storage in all |
| `--max-channels` | 1000 | Channels in all |
| `--threads` | 8 | Requests served at once |
| `--max-calls` | 16 | Voice calls at once; 0 turns calls off |
| `--node` | off | Run the Veilid node for account holders |
| `--node-dir` | `<dir>/node` | Where the node keeps its data |
| `--max-accounts` | 4 | People who can use this as their personal relay |

When a limit is reached the relay answers `507` and the app sends that
picture over Veilid instead.

## Upgrading and backups

Stop the service, replace the binary, start it again. The data directory
holds nothing that cannot be lost: a blob that disappears is a picture one
person has to send again, and a node that starts afresh is told by each
phone what to open the next time it connects. There is no reason to back it
up.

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
  which records and routes belong to which account, and one account cannot
  read a record another opened.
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
  on a Kast relay, never an address inside the relay's own network. The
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
many run at once; `--max-calls 0` turns calls off, and the app then says so.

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
