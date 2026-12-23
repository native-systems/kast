Kast relay for Windows (64-bit, x86-64)

A relay is a small server for the Kast messaging app. As a personal relay it
stays on the Veilid network in your phone's place and carries your pictures,
files and calls. What it can and cannot see is explained in the app, under
Settings > Personal relay.

To run it

1. Unpack this folder on a computer that stays on, for example to
   C:\kast-relay.
2. Choose a setup key: a long phrase only you know. The app asks for it once.
3. Open PowerShell in that folder and run:

     .\kast-relay.exe --setup-key "your setup key"

   If Windows Firewall asks, allow it. The first start takes up to a minute
   while it joins the network. It keeps its data in the folder
   kast-relay-data, beside the program.
4. In Kast: Settings > Personal relay. Enter http:// then this computer's
   address then :8787, for example http://192.168.1.20:8787, and the setup
   key.

To reach it from anywhere, without touching your router

Start it with --onion instead:

     .\kast-relay.exe --onion --setup-key "your setup key"

It then joins the Tor network by itself and, after a minute or two, prints
an address that ends in .onion. Enter that address in Kast as the relay's
address, exactly as printed, with the setup key. The app reaches it through
Tor from any network; nothing has to be forwarded or installed. It is slower
than a direct connection, and calls have a delay. The address stays the same
as long as the folder kast-relay-data is kept; whoever has that folder can
pass for your relay.

Started like this, the relay is reached through that address only: it does
not listen on your network, Windows Firewall has nothing to ask, and the
address in step 4 does not work. To have both, add --listen 0.0.0.0:8787.

Good to know

- The phone must be able to reach this computer. On the same Wi-Fi its local
  address works (run "ipconfig" to see it). From elsewhere, use --onion as
  above, or have your router forward port 8787 to it.
- The relay speaks plain HTTP, and the app warns about that: someone on the
  network path could take over your account on the relay. For use outside
  your own network, use the .onion address, which Tor encrypts, or put an
  HTTPS reverse proxy in front of it.
- Leave the PowerShell window open: closing it stops the relay.
- ".\kast-relay.exe --help" lists every option.
