Kast relay for Linux (64-bit: x86-64 or ARM, as the package's name says)

A relay is a small server for the Kast messaging app. As a personal relay it
stays on the Veilid network in your phone's place and carries your pictures,
files and calls. What it can and cannot see is explained in the app, under
Settings > Personal relay.

To run it

1. Unpack this folder on a computer that stays on:

     tar xzf kast-relay-linux-*.tar.gz
     cd kast-relay

2. Make a setup key: a long random secret, which the app asks for once.
   This makes one, in a file that only you can read, and shows it:

     (umask 077; head -c 24 /dev/urandom | base64 > setup-key)
     cat setup-key

3. Run the relay, with the key in its environment:

     KAST_RELAY_SETUP_KEY=$(cat setup-key) ./kast-relay

   The first start takes up to a minute while it joins the network. It keeps
   its data in the folder kast-relay-data, where it was started.
4. In Kast: Settings > Personal relay. Enter http:// then this computer's
   address then :8787, for example http://192.168.1.20:8787, and the setup
   key.

To reach it from anywhere, without touching your router

Start it with --onion instead:

     KAST_RELAY_SETUP_KEY=$(cat setup-key) ./kast-relay --onion

It then joins the Tor network by itself and, after a minute or two, prints
an address that ends in .onion. Enter that address in Kast as the relay's
address, exactly as printed, with the setup key. The app reaches it through
Tor from any network; nothing has to be forwarded or installed. It is slower
than a direct connection, and calls have a delay. The address stays the same
as long as the folder kast-relay-data is kept; whoever has that folder can
pass for your relay.

Started like this, the relay is reached through that address only: it does
not listen on your network, and the address in step 4 does not work. To have
both, add --listen 0.0.0.0:8787.

Good to know

- The phone must be able to reach this computer. On the same Wi-Fi its local
  address works (run "ip addr" to see it), if the computer's firewall lets
  port 8787 in. From elsewhere, use --onion as above, or have your router
  forward port 8787 to it.
- The relay speaks plain HTTP, and the app warns about that: someone on the
  network path could take over your account on the relay. For use outside
  your own network, use the .onion address, which Tor encrypts, or put an
  HTTPS reverse proxy in front of it.
- Whoever has the setup key can use your relay. It can also be given on the
  command line, as --setup-key "your setup key", but it then stays in the
  shell's history and shows in the list of processes, to everybody who uses
  this computer. The way above keeps it out of both.
- Closing the terminal stops the relay. To have it start with the computer,
  kast-relay.service in this folder is a systemd unit; its first lines say
  where the program and the setup key go.
- The program needs glibc 2.31 or newer: Debian 11, Ubuntu 20.04, Raspberry
  Pi OS (64-bit) of 2021, or later. If it does not start and names GLIBC,
  the system is older than that. "Exec format error" means the package is
  for the other kind of processor.
- "./kast-relay --help" lists every option.
