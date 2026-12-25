#!/bin/sh
# Build the relay programs the Android app is to carry and pack them where
# the app picks them up (app/assets/relay/). The app carries the ones named
# here and no others: a package left from an earlier run is removed.
#
#   relay/deploy/package.sh windows linux linux-arm64   # all three
#   relay/deploy/package.sh linux                       # one
#   relay/deploy/package.sh none            # none: the app offers no program
#   relay/deploy/package.sh                 # say what the next build carries
#
# windows:     x86-64. Needs the Rust target x86_64-pc-windows-gnu, the
#              MinGW-w64 compiler with POSIX threads, and NASM, on the PATH.
# linux:       x86-64.
# linux-arm64: 64-bit ARM, such as a Raspberry Pi 3 or later with a 64-bit
#              system.
#
# Both Linux programs are built with cargo-zigbuild and zig, on the PATH, so
# that they run where the C library is glibc 2.31 or newer (Debian 11,
# Ubuntu 20.04), whatever this machine has; KAST_GLIBC names another version.
# linux-arm64 also needs the Rust target aarch64-unknown-linux-gnu.
set -eu
cd "$(dirname "$0")/../.."
dir=app/assets/relay
win=$dir/kast-relay-windows-x86_64.zip
lin=$dir/kast-relay-linux-x86_64.tar.gz
arm=$dir/kast-relay-linux-aarch64.tar.gz
glibc=${KAST_GLIBC:-2.31}

carried() {
    found=
    for f in "$win" "$lin" "$arm"; do
        if [ -f "$f" ]; then
            [ -n "$found" ] || echo "The next build of the app carries:"
            found=1
            echo "  $(basename "$f")  $((($(wc -c < "$f") + 500000) / 1000000)) MB  sha256 $(sha256sum "$f" | cut -d' ' -f1)"
        fi
    done
    [ -n "$found" ] || echo "The next build of the app carries no relay program."
}

if [ $# -eq 0 ]; then
    carried
    exit 0
fi

windows= linux= arm64=
for a in "$@"; do
    case $a in
        windows) windows=1 ;;
        linux) linux=1 ;;
        linux-arm64) arm64=1 ;;
        none) ;;
        *) echo "$0: unknown system '$a' (windows, linux, linux-arm64 or none)" >&2; exit 2 ;;
    esac
done

# build <cargo's subcommand> <target>
# --locked: with the versions Cargo.lock names, or not at all
build() {
    CARGO_PROFILE_RELEASE_STRIP=true CARGO_PROFILE_RELEASE_DEBUG=false \
        cargo "$1" -p kast-relay --release --locked --target "$2"
}

# pack_linux <target> <package>: build for one kind of Linux and pack it
pack_linux() {
    build zigbuild "$1.$glibc"
    rm -f "$tmp"/kast-relay/*
    install -m 755 "target/$1/release/kast-relay" "$tmp/kast-relay/"
    install -m 644 relay/deploy/linux-README.txt "$tmp/kast-relay/README.txt"
    install -m 644 relay/deploy/kast-relay.service "$tmp/kast-relay/"
    tar -C "$tmp" --owner=0 --group=0 --numeric-owner -cf - kast-relay | gzip -9 > "$2"
}

# Removed first, so that a build that fails leaves nothing stale behind
rm -f "$win" "$lin" "$arm"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/kast-relay"

if [ -n "$windows" ]; then
    T=x86_64-pc-windows-gnu
    export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="${MINGW_CC:-x86_64-w64-mingw32-gcc}"
    export CC_x86_64_pc_windows_gnu="${MINGW_CC:-x86_64-w64-mingw32-gcc}"
    export CXX_x86_64_pc_windows_gnu="${MINGW_CXX:-x86_64-w64-mingw32-g++}"
    export AR_x86_64_pc_windows_gnu="${MINGW_AR:-x86_64-w64-mingw32-ar}"
    build build $T
    rm -f "$tmp"/kast-relay/*
    cp target/$T/release/kast-relay.exe "$tmp/kast-relay/"
    # Windows Notepad of any age reads CRLF
    sed 's/$/\r/' relay/deploy/windows-README.txt > "$tmp/kast-relay/README.txt"
    (cd "$tmp" && python3 -c "
import zipfile,sys
with zipfile.ZipFile(sys.argv[1],'w',zipfile.ZIP_DEFLATED,compresslevel=9) as z:
    for n in ('kast-relay/README.txt','kast-relay/kast-relay.exe'): z.write(n)
" "$OLDPWD/$win")
fi

[ -z "$linux" ] || pack_linux x86_64-unknown-linux-gnu "$lin"
[ -z "$arm64" ] || pack_linux aarch64-unknown-linux-gnu "$arm"

carried
