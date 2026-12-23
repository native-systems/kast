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
Without it, the build is signed with the debug key and must not be
distributed. A phone that has a debug-signed build cannot take the signed one
over it: `KAST_DEBUG_SIGNED=1` in the environment keeps the debug key for a
build that goes on such a test phone. Check which one a build carries:

```
$ANDROID_HOME/build-tools/<version>/apksigner verify --print-certs \
  app/build/app/outputs/flutter-apk/app-release.apk
```

A debug-signed build shows `CN=Android Debug`.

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
3. **Checks.**
   ```
   cargo fmt --all -- --check && cargo clippy --workspace --all-targets && cargo test --workspace
   cd app && flutter analyze && flutter test
   ```
4. **Try it for real.** Unit tests do not touch the network. Follow
   [TESTING.md](TESTING.md): at least invite, message both ways with the
   contact offline and online, a picture, and a group, between the app and
   the Linux client. Install the new build over the previous release and
   check that existing conversations are still there.
5. **Screenshots**, if a screen changed: retake it on a phone with made-up
   content (see CONTRIBUTING.md). For a store listing, copy
   `docs/screenshots/` to
   `fastlane/metadata/android/en-US/images/phoneScreenshots/`.
6. **Build.**
   ```
   cd app
   STAMP="--dart-define=KAST_COMMIT=$(git describe --always --dirty) --dart-define=KAST_BUILD_TIME=$(date -u +%Y-%m-%dT%H:%MZ)"
   flutter build apk --release --target-platform android-arm64 $STAMP   # direct download
   flutter build appbundle --release $STAMP                             # store upload
   cargo build --release --workspace                                # Linux client and relay
   ```
   `STAMP` puts the commit and build time in Settings → About. Build from the
   release commit with a clean tree so the commit shown has no `-dirty` suffix.
7. **Tag** the commit `v1.2.0` and publish the files with their SHA-256 sums.

## The relay program inside the app

The app can carry the relay for other systems and hand it to its user
(Settings → Personal relay → Get the relay program), for people who cannot
download it. The programs are built, not committed. Before building the app:

```
relay/deploy/package-windows.sh    # → app/assets/relay/kast-relay-windows-x86_64.zip
```

It needs the Rust target `x86_64-pc-windows-gnu`, the MinGW-w64 compiler
with POSIX threads (Debian: `gcc-mingw-w64-x86-64-posix`,
`g++-mingw-w64-x86-64-posix`) and `nasm`. An app built without the zip has
no such section. The zip adds about 23 MB to the APK (16 MB before the relay carried Tor). The Windows program
has never been run: see [TESTING.md](TESTING.md).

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
