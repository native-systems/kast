# Running a private relay

Pictures and files are slow over the Veilid network. Two contacts can agree
on a **private relay**: a small server that holds their encrypted pictures
and files until the other side fetches them. Messages never go through it.

You need a machine that is always on and reachable from the internet, and a
domain name for HTTPS. A relay uses very little: it is one process, and it
keeps blobs as files in one directory.

## What a relay sees

It cannot read what it holds: every blob is encrypted on the sender's device
with a key that travels only inside the conversation. It does see the
network addresses of the people using it, the size of each blob and the
times. It knows that two addresses share a channel, and when and for how long they
are in a [call](#voice-calls). It writes none of this
to its log, but whoever runs the machine could record it. Run a relay for
people who are comfortable with you seeing that much, and use one run by
someone you would trust with it.

## Install

Build it from this repository:

```
cargo build --release -p kast-relay
sudo install target/release/kast-relay /usr/local/bin/
```

Choose a setup key. Only people who know it can open channels on your
relay; without one, anybody who finds the relay can use its storage.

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

## HTTPS

The relay speaks plain HTTP on `127.0.0.1:8787`. Put a web server in front
of it that adds HTTPS. **Do not expose it without HTTPS**: the secret that
protects a channel is sent with every request, and anyone who can read it
on the way can use that channel's storage, though still not read its
contents.

With [Caddy](https://caddyserver.com), which obtains certificates by itself,
[`relay/deploy/Caddyfile`](../relay/deploy/Caddyfile) is all that is needed.
With another web server, forward everything to `127.0.0.1:8787`, allow
request bodies of 9 MB, and turn off its access log if you do not want
addresses recorded.

Check it from elsewhere:

```
curl https://relay.example.org/
{"kast_relay":1,"max_bytes":8388608,"ttl_days":30,"channel_bytes":268435456,"setup_key":true}
```

## Using it

In the app: open a contact, tap the info button, then **Private relay**.
Enter the relay's address and your setup key and tap **Propose**. Your
contact is asked whether they accept; nothing goes through the relay until
they do. The setup key stays on your device: your contact does not need it.

With the Linux client:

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

When a limit is reached the relay answers `507` and the app sends that
picture over Veilid instead.

## Upgrading and backups

Stop the service, replace the binary, start it again. The data directory
holds nothing that cannot be lost: a blob that disappears is a picture one
person has to send again. There is no reason to back it up.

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
