#!/bin/sh
# Known vulnerabilities in the Rust crates of what is published, looked up
# in the RustSec advisory database (https://rustsec.org) with cargo-deny.
#
#   tool/audit.sh            # both of these
#   tool/audit.sh rust       # the Linux client and the relay: Cargo.lock
#   tool/audit.sh android    # the Veilid library inside the Android app
#
# The Veilid library is not in Cargo.lock. The app's "veilid" plugin, a git
# dependency that app/pubspec.lock pins to a commit, compiles it where
# "flutter pub get" checked Veilid out, with the Cargo.lock of that checkout:
# Veilid's, not this repository's. "android" finds that lockfile and checks
# the crates the library is built from for Android, and no others.
#
# The plugin runs cargo without --locked, and nothing offers to make it. So
# "android" also stops if the checkout is not the pinned commit, if anything
# in it was changed, or if cargo would have to rewrite the lockfile to build:
# any of these means the library is not built from the crates checked here.
# Run it after "flutter pub get", and again after the build of a release.
#
# Needs cargo, git, python3 and cargo-deny on the PATH. CI installs
# cargo-deny 0.22.3 (.github/workflows/ci.yml); by hand:
#   cargo install --locked cargo-deny@0.22.3
#
# What is held against the crates, and which advisories are set aside and
# why: tool/deny.toml and tool/deny-android.toml.
set -eu
cd "$(dirname "$0")/.."

fail() {
    echo "tool/audit.sh: $*" >&2
    exit 1
}

need() {
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || fail "$tool is not on the PATH (the first lines of this script say what it needs)"
    done
}

# aside <config>: name the advisories that the configuration sets aside
aside() {
    ids=$(sed -n 's/^ *{ *id *= *"\([^"]*\)".*/\1/p' "$1" | tr '\n' ' ')
    [ -z "$ids" ] || echo "Set aside, each with its reason in $1: $ids"
}

rust() {
    need cargo cargo-deny
    echo "== The Linux client and the relay: $PWD/Cargo.lock"
    aside tool/deny.toml
    cargo-deny --manifest-path Cargo.toml --workspace --locked \
        --config tool/deny.toml check --show-stats advisories
}

android() {
    need cargo cargo-deny git python3
    echo "== The Veilid library inside the Android app"

    # Where the plugin is, as the build is told: the package configuration
    # that "flutter pub get" writes
    packages=app/.dart_tool/package_config.json
    [ -f "$packages" ] || fail "$packages is missing: run \"flutter pub get\" in app/ first"
    plugin=$(python3 -c '
import json, os, sys, urllib.parse
path = sys.argv[1]
for package in json.load(open(path))["packages"]:
    if package["name"] == "veilid":
        uri = urllib.parse.urlparse(package["rootUri"])
        root = urllib.parse.unquote(uri.path)
        if uri.scheme != "file":
            root = os.path.join(os.path.dirname(path), root)
        print(os.path.realpath(root))
' "$packages")
    [ -n "$plugin" ] || fail "$packages names no package \"veilid\""

    # The crate the plugin builds (hook/build.dart: cratePath "rust"), and
    # the lockfile cargo uses for it: the one of the workspace it is in
    manifest=$plugin/rust/Cargo.toml
    [ -f "$manifest" ] || fail "$manifest is missing: the plugin no longer builds its library from rust/"
    workspace=$(cargo locate-project --workspace --manifest-path "$manifest" --message-format plain)
    lock=$(dirname "$workspace")/Cargo.lock
    [ -f "$lock" ] || fail "there is no $lock: the build would choose every crate's version afresh"

    # The checkout is the commit that app/pubspec.lock pins, untouched
    pinned=$(awk '
        /^  [^ ]/ { inside = ($1 == "veilid:") }
        inside && $1 == "resolved-ref:" { gsub(/"/, "", $2); print $2 }
    ' app/pubspec.lock)
    [ -n "$pinned" ] || fail "app/pubspec.lock pins \"veilid\" to no commit: it is no longer a git dependency, and this script has to follow"
    top=$(git -C "$plugin" rev-parse --show-toplevel)
    head=$(git -C "$top" rev-parse HEAD)
    [ "$head" = "$pinned" ] || fail "$top is at $head, and app/pubspec.lock pins $pinned"
    changed=$(git --no-optional-locks -C "$top" status --porcelain)
    [ -z "$changed" ] || fail "$top is not as Veilid published it:
$changed
Cargo.lock among these means that a build rewrote it, and that the library
holds other crates than the ones checked. Remove that directory and run
\"flutter pub get\" to have it afresh."

    echo "Veilid at $pinned"
    echo "Lockfile: $lock"
    aside tool/deny-android.toml
    # --locked: cargo-deny asks cargo for the crates, and cargo refuses if
    # the lockfile does not fit the manifests, as a build would rewrite it
    cargo-deny --manifest-path "$manifest" --locked \
        --config tool/deny-android.toml check --show-stats advisories
}

case ${1:-all} in
    rust) rust ;;
    android) android ;;
    all)
        # Each in a shell of its own, so that the second runs whatever the
        # first finds
        status=0
        sh tool/audit.sh rust || status=1
        sh tool/audit.sh android || status=1
        exit $status
        ;;
    *)
        echo "usage: tool/audit.sh [rust|android]" >&2
        exit 2
        ;;
esac
