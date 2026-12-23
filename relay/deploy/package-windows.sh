#!/bin/sh
# Build the relay for Windows x86-64 and pack it where the Android app picks
# it up (app/assets/relay/). Needs the Rust target x86_64-pc-windows-gnu, the
# MinGW-w64 compiler with POSIX threads, and NASM, on the PATH.
set -eu
cd "$(dirname "$0")/../.."
T=x86_64-pc-windows-gnu
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="${MINGW_CC:-x86_64-w64-mingw32-gcc}"
export CC_x86_64_pc_windows_gnu="${MINGW_CC:-x86_64-w64-mingw32-gcc}"
export CXX_x86_64_pc_windows_gnu="${MINGW_CXX:-x86_64-w64-mingw32-g++}"
export AR_x86_64_pc_windows_gnu="${MINGW_AR:-x86_64-w64-mingw32-ar}"
CARGO_PROFILE_RELEASE_STRIP=true CARGO_PROFILE_RELEASE_DEBUG=false \
    cargo build -p kast-relay --release --target $T
out=app/assets/relay/kast-relay-windows-x86_64.zip
tmp=$(mktemp -d)
mkdir "$tmp/kast-relay"
cp target/$T/release/kast-relay.exe "$tmp/kast-relay/"
# Windows Notepad of any age reads CRLF
sed 's/$/\r/' relay/deploy/windows-README.txt > "$tmp/kast-relay/README.txt"
rm -f "$out"
(cd "$tmp" && python3 -c "
import zipfile,sys
with zipfile.ZipFile(sys.argv[1],'w',zipfile.ZIP_DEFLATED,compresslevel=9) as z:
    for n in ('kast-relay/README.txt','kast-relay/kast-relay.exe'): z.write(n)
" "$OLDPWD/$out")
rm -rf "$tmp"
ls -l "$out"
sha256sum "$out"
