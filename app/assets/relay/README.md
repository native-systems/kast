Relay programs the app can hand to its user (Settings → Personal relay →
Get the relay program). They are built, not kept in the repository, by
`relay/deploy/package.sh`: see docs/RELEASING.md. The app offers whichever
of these it finds here, and has no such section when it finds none:

- `kast-relay-windows-x86_64.zip`
- `kast-relay-linux-x86_64.tar.gz`
- `kast-relay-linux-aarch64.tar.gz`
