# Publishing a release

What has to happen before a build goes to other people. The steps marked
**once** are done a single time for the project.

## Once: a signing key

Android accepts an update only if it is signed with the same key as the
installed app. That key is the project's identity on every phone: keep it
offline, keep a backup, and never commit it.

```
keytool -genkey -v -keystore ~/kast-release.jks -keyalg RSA -keysize 4096 \
  -validity 10000 -alias kast
```

Then create `app/android/key.properties`, which git ignores:

```
storeFile=/home/you/kast-release.jks
storePassword=…
keyAlias=kast
keyPassword=…
```

With that file present, `flutter build apk --release` signs with your key.
Without it, a release build stops and says that the key is missing: a release
is never signed with the debug key unasked. Debug builds, `flutter run`
among them, need no key.

A phone that has a debug-signed build cannot take the signed one over it.
For a build that goes on such a test phone, `KAST_DEBUG_SIGNED=1` in the
environment signs the release with the debug key, with or without
`key.properties`, and the build prints a warning framed in asterisks. Only
the value `1` does this: any other, `0` and the empty value included, counts
as not set. A debug-signed build is for your own test phone and nobody else:
the debug key lies unprotected on the build machine, and whoever has it can
sign an update to that build.

Which key a build carries is checked at every release: **Check the
signature**, [below](#each-release).

## Once: a key for what is published

A SHA-256 sum beside a download shows that the file arrived whole. It does
not show who made it: whoever can replace the file can replace the sum. So
the list of sums is signed, with [minisign](https://jedisct1.github.io/minisign/):
its key is one line of text, there is nothing to configure, and checking is
one command. (GPG does the same for those who already use it; one tool is
enough.)

Make the key pair, once, in the top folder of the repository, with the line
for the minisign you have:

```
minisign -G -p docs/release-key.pub -s ~/kast-release.minisign.key       # minisign 0.12 or older
minisign -G -E -p docs/release-key.pub -s ~/kast-release.minisign.key    # minisign 2.0 or newer
```

Either makes an Ed25519 key, which every minisign can check. Without `-E`,
minisign 2 makes a post-quantum key that only minisign 2 can check, and many
systems still carry 0.12, Debian 13 among them. A second, post-quantum
signature can be added beside the first one later.

The secret key is `~/kast-release.minisign.key`, under the password
minisign asks for. Keep it as the app's signing key is kept: offline, with
a backup, never in the repository. The public key is `docs/release-key.pub`,
and it is only worth what the way to it is worth. Publish it in two places
that do not fall together:

- in the repository: commit `docs/release-key.pub`, and quote the key (the
  file's second line) in the README where it says how to get the app;
- where the files are offered for download, on a page of the distributor's
  own, so that someone who can change one of the two cannot change both.

The key does not change from one release to the next. If it ever must, the
last release signed with the old key says so and names the new one.

## Once: decisions only the maintainers can make

- **A license.** The repository has none yet; nobody else may legally
  redistribute the code until it does.
- **The application id.** It is `io.nativesystems.kast`. It cannot change after
  the first public release without becoming a different app.
- **A security contact**, to name in [SECURITY.md](../SECURITY.md).
- **Where it is published**: a store account, F-Droid, or downloads from the
  repository's releases.

## Each release

1. **Version.** Set `version:` in `app/pubspec.yaml` (`1.2.0+7`: the name,
   then a build number that only ever grows) and `kastVersion` in
   `app/lib/main.dart`; a test fails if the two differ. Set the versions in
   `Cargo.toml` and `relay/Cargo.toml`.
2. **Changelog.** Add the release to [CHANGELOG.md](../CHANGELOG.md), and a
   short text to `fastlane/metadata/android/en-US/changelogs/<build number>.txt`.
3. **Checks.** `--locked` and `--enforce-lockfile` hold cargo and pub to the
   versions the two lockfiles name.
   ```
   cargo fmt --all -- --check && cargo clippy --workspace --all-targets --locked && cargo test --workspace --locked
   cd app && flutter pub get --enforce-lockfile && flutter analyze && flutter test
   ```
4. **Known vulnerabilities.** From the top of the repository:
   ```
   tool/audit.sh
   ```
   It looks every Rust crate up in the [RustSec](https://rustsec.org)
   advisory database: those of `Cargo.lock`, which are the Linux client and
   the relay, and those of the Veilid library inside the app, which are
   **not** in `Cargo.lock` (see [below](#the-veilid-library-inside-the-app)).
   It needs `flutter pub get` to have run, and `cargo-deny`, in the version
   CI uses: `cargo install --locked cargo-deny@0.22.3`. No release goes
   out while it fails. An advisory is either answered by an update or, if it
   cannot matter here, set aside in `tool/deny.toml` or
   `tool/deny-android.toml` with the reason and a date; the script names the
   ones set aside each time it runs. Read the reasons again before a release:
   they were true of the code as it was.
5. **Try it for real.** Unit tests do not touch the network. Follow
   [TESTING.md](TESTING.md): at least invite, message both ways with the
   contact offline and online, a picture, and a group, between the app and
   the Linux client. Install the new build over the previous release and
   check that existing conversations are still there.
6. **Screenshots**, if a screen changed: retake it on a phone with made-up
   content (see CONTRIBUTING.md). For a store listing, copy
   `docs/screenshots/` to
   `fastlane/metadata/android/en-US/images/phoneScreenshots/`.
7. **Build.** First settle which relay programs the app carries, if any
   (see [below](#the-relay-program-inside-the-app)).
   ```
   relay/deploy/package.sh none      # or: windows linux linux-arm64
   cd app
   STAMP="--dart-define=KAST_COMMIT=$(git describe --always --dirty) --dart-define=KAST_BUILD_TIME=$(date -u +%Y-%m-%dT%H:%MZ)"
   flutter build apk --release --target-platform android-arm64 $STAMP   # direct download
   flutter build appbundle --release $STAMP                             # store upload
   cd ..
   cargo build --release --workspace --locked                           # Linux client and relay
   tool/audit.sh android                                                # Veilid's lockfile is as it was
   ```
   `STAMP` puts the commit and build time in Settings → About. Build from the
   release commit with a clean tree so the commit shown has no `-dirty` suffix.
   The last line is there because the app's build runs cargo on Veilid
   without `--locked`: it fails if that build rewrote Veilid's lockfile, and
   the app then holds crates nobody checked.
8. **Check the signature** of what was built, before it goes anywhere:
   ```
   $ANDROID_HOME/build-tools/<version>/apksigner verify --print-certs \
     app/build/app/outputs/flutter-apk/app-release.apk
   keytool -printcert -jarfile app/build/app/outputs/bundle/release/app-release.aab
   ```
   For the APK, `Signer #1 certificate DN` must name the release key and
   `Signer #1 certificate SHA-256 digest` must be the number of the release
   certificate, the same at every release. For the bundle, the line `SHA256:`
   is that number in capitals with colons. `CN=Android Debug` is a
   debug-signed build: it is not published, whatever else is right with it.
9. **Sign what is published.** Put the files that go out into one folder,
   under the names they go out with (`kast-1.2.0.apk` for the APK), and in
   that folder:
   ```
   sha256sum kast-1.2.0.apk <every other file> > SHA256SUMS
   CERT=$($ANDROID_HOME/build-tools/<version>/apksigner verify --print-certs kast-1.2.0.apk \
     | sed -n 's/^Signer #1 certificate SHA-256 digest: //p')
   minisign -S -s ~/kast-release.minisign.key -m SHA256SUMS \
     -t "Kast 1.2.0, $(date -u +%Y-%m-%d). APK signing certificate, SHA-256: $CERT"
   minisign -V -p <the repository>/docs/release-key.pub -m SHA256SUMS
   ```
   The third command asks for the key's password and writes
   `SHA256SUMS.minisig`. The fourth checks it as a downloader will, and
   prints the comment that was signed with it: the version, the date and the
   certificate's number, which must be the one from step 8.
10. **Tag and publish.** Tag the commit `v1.2.0`. Publish the files with
    `SHA256SUMS` and `SHA256SUMS.minisig`, and in the text of the release:
    - **the SHA-256 of the APK's signing certificate** (`$CERT` above). It is
      the same at every release. The app shows it under Settings → Share
      Kast and tells people to compare it, and it is what Android itself
      holds an update to: a number that differs from the last release's is
      another signer.
    - **how to check a download**, with the public key from
      `docs/release-key.pub`:
      ```
      minisign -V -p release-key.pub -m SHA256SUMS
      sha256sum -c --ignore-missing SHA256SUMS
      ```
      The first line says whether the list of sums is the publisher's, the
      second whether the files are the ones in the list.

## The Veilid library inside the app

Most of the app's native code is Veilid, and none of it is built from this
repository's `Cargo.lock`. The `veilid` Flutter plugin is a git dependency,
which `app/pubspec.lock` pins to a commit. `flutter pub get` checks that
commit out into the pub cache, and the app's build compiles the plugin's
Rust crate there, with the `Cargo.lock` of that checkout: Veilid's own. Its
crates are close to this repository's and not the same; at Veilid 0.6.0 it
has an older `serde_json`, `rustls` and `tokio`, for example. An audit of
`Cargo.lock` says nothing about them.

`tool/audit.sh android` is the check that does:

- It finds the plugin where the build finds it (the package configuration
  that `flutter pub get` writes), the crate the plugin builds, and the
  lockfile cargo uses for that crate.
- It checks the crates that are compiled for Android, about 310 of the 665
  in that lockfile at Veilid 0.6.0, against the advisory database, with the
  settings in `tool/deny-android.toml`.
- It fails if the checkout is not the commit `app/pubspec.lock` pins, if any
  file in it was changed or added, or if the lockfile does not fit Veilid's
  manifests.

The third point is there because the plugin runs cargo without `--locked`,
and there is no supported way to make it: cargo has no setting or
environment variable for it, and the plugin's build hook takes no extra
arguments for cargo. A lockfile that fits the manifests is one cargo leaves
alone, and a checkout that is unchanged after the build is the proof that it
did. Hence the check before the build and again after it.

This repository cannot update a crate in Veilid's lockfile. An advisory
against one of them is answered by moving the app to a Veilid release that
has the fix (`ref:` in `app/pubspec.yaml`, then `flutter pub get`), or, when
the code in question is not in the library, by an entry in
`tool/deny-android.toml` that says why and expires. Carrying a patched copy
of Veilid is a larger step, not taken so far.

## The relay program inside the app

The app can carry the relay for other systems and hand it to its user
(Settings → Personal relay → Get the relay program), for people who cannot
download it. Which ones it carries is decided before the app is built, by
what is in `app/assets/relay/`. The programs are built, not committed, and
one script puts them there:

```
relay/deploy/package.sh windows linux linux-arm64   # all three
relay/deploy/package.sh linux                       # one
relay/deploy/package.sh none                        # none
relay/deploy/package.sh                             # say what is there now
```

The app carries the ones named and no others: the script first removes what
an earlier run left. An app built with none has no such section and is no
larger. **Run it before every release build**, with the systems that build is
to carry or with `none`, so that a package left from an earlier build does
not go out unnoticed; it ends by listing what the next build will carry,
with sizes and SHA-256 sums.

| Named | Package | For | Adds to the APK |
|---|---|---|---|
| `windows` | `kast-relay-windows-x86_64.zip` | Windows, x86-64 | 23 MB |
| `linux` | `kast-relay-linux-x86_64.tar.gz` | Linux, x86-64, glibc 2.31 or newer | 19 MB |
| `linux-arm64` | `kast-relay-linux-aarch64.tar.gz` | Linux, 64-bit ARM, glibc 2.31 or newer | 18 MB |

What the script needs on the PATH:

- `windows`: the Rust target `x86_64-pc-windows-gnu`, the MinGW-w64 compiler
  with POSIX threads (Debian: `gcc-mingw-w64-x86-64-posix`,
  `g++-mingw-w64-x86-64-posix`) and `nasm`.
- `linux` and `linux-arm64`: [`cargo-zigbuild`](https://github.com/rust-cross/cargo-zigbuild)
  and `zig` (0.13 was used), which link against an old glibc whatever the
  build machine has: built plainly on Debian 13, the program asked for glibc
  2.38. `KAST_GLIBC=2.28` and the like choose another version. `linux-arm64`
  also needs the Rust target `aarch64-unknown-linux-gnu`.

A first build of each takes half an hour or so. To add a system: a package in
the script, and its file name in `relayPrograms` in
`app/lib/chat_engine.dart`. What has and has not been run is in
[TESTING.md](TESTING.md).

## Compatibility

Profiles are stored in a versioned file and migrated on start; never ship a
build that cannot read the previous release's profile. On the wire, add
optional fields and keep reading the old ones: two people rarely update on
the same day.

Code shrinking stays off for release builds: Veilid loads its Android
key-storage classes from native code, and the shrinker would remove them.

## The store listing

`fastlane/metadata/android/en-US/` holds the title, the short and full
descriptions and the per-release notes, in the layout that fastlane and
F-Droid read. A store will also ask for a privacy policy: [PRIVACY.md](../PRIVACY.md)
is written to serve as one. The app's data-safety answers follow from it: no
data collected, no data shared, data encrypted in transit, and the QR
scanner (ZXing, no network use) as needing no third-party disclosure.
