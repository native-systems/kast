# Contributing

Thank you for looking into Kast. It is a small codebase with three parts:

| Part | Path | Language |
| --- | --- | --- |
| Android app | `app/` | Dart (Flutter), a little Kotlin |
| Linux client | `src/main.rs` | Rust |
| Relay | `relay/` | Rust |

The two clients implement the same protocol, described in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). A change to what goes on the
wire has to be made in both, and should stay readable by the previous
version wherever possible: add optional fields rather than change the
meaning of existing ones.

## Building

```
cargo build --workspace          # Linux client and relay
cargo test --workspace

cd app
flutter pub get
flutter analyze
flutter test
KAST_DEBUG_SIGNED=1 flutter build apk --release --target-platform android-arm64
```

`KAST_DEBUG_SIGNED=1` signs a trial build with the debug key; without it, and
without `app/android/key.properties`, a release build stops. See
[docs/RELEASING.md](docs/RELEASING.md).

The app needs Flutter 3.50 or later and JDK 21. The first build compiles
Veilid for Android and takes several minutes.

## Before you send a change

- `cargo fmt`, `cargo clippy --workspace` and `dart format app/lib app/test`
  leave nothing to change.
- `cargo test --workspace`, `flutter analyze` and `flutter test` pass. CI
  runs the same commands, and `tool/audit.sh`, which looks the Rust
  dependencies up in the RustSec advisories.
- Anything that touches encryption, keys or what an observer can see comes
  with an update to [SECURITY.md](SECURITY.md). If a limit is introduced or
  removed, the list of known gaps there changes too.
- Text shown to users is plain: say what happens and what the user can do,
  without jargon. Look at the existing strings for tone.

## Testing against the real network

Unit tests cover the parts that need no network. The rest is tested by
running two or more profiles of the Linux client against each other, and
against the app on a device:

```
./target/debug/kast -p alice invite bob
./target/debug/kast -p bob accept alice <code>
./target/debug/kast -p alice chat bob
```

Each `-p` profile is a separate identity under `.kast/`. Please say in your
pull request what you ran and what you saw.

## Screenshots

The screenshots in `docs/screenshots/` were taken during the beta tests, on
Android emulators and a phone, between profiles of made-up people. Those profiles and their pictures
are not in the repository, so retake a screenshot by hand when its screen
changes, with made-up content only.

To look at the main screens without a phone, this renders them from the app's
own widgets into `app/build/screenshots/`:

```
cd app && flutter test tool/screenshots_test.dart
```

## Security problems

Please do not open a public issue for a vulnerability. See
[SECURITY.md](SECURITY.md#reporting-a-problem).
