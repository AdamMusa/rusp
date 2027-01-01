#!/bin/sh
# The Windows release build (windows-x86_64), run in MSYS2's UCRT64 shell:
# Spinel at the pin built with MinGW-w64 gcc against the UCRT (Spinel's
# win32.mk: programs link statically, so neither spinel.exe nor an app
# built with it needs a MinGW DLL), Fluxpinel, SQLite and rusp-lsp, with
# toolchain-windows-x86_64.json, as on the other platforms (the rusp command
# is the gem's Ruby). Then every .exe and .dll is checked to load only
# Windows' own DLLs.
#
#   sh script/release_windows.sh [OUT]
#
# The work directory is RUSP_RELEASE_WORK (default tmp/release).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/pkg}"
WORK="${RUSP_RELEASE_WORK:-$ROOT/tmp/release}"
mkdir -p "$WORK" "$OUT"
REV="$(sed -n 1p "$ROOT/SPINEL_VERSION" | tr -d '\r')"
REPO="$(sed -n 2p "$ROOT/SPINEL_VERSION" | tr -d '\r')"
SP="$WORK/spinel"
[ -d "$SP/.git" ] || { git init -q "$SP" && git -C "$SP" remote add origin "$REPO"; }
git -C "$SP" -c core.autocrlf=false fetch -q --depth 1 origin "$REV"
git -C "$SP" -c core.autocrlf=false -c advice.detachedHead=false checkout -q "$REV"
unset SPINEL
(cd "$SP" && make deps && make -j"$(nproc)")
"$SP/spinel" -v
ls -la "$SP" "$SP/bin" | head -40
# Fluxpinel, the interpreter of rusp server, rusp console and the db: commands
(cd "$SP" && make fluxpinel)

ruby "$ROOT/script/release_toolchain.rb" --spinel "$SP" \
  --out "$OUT" --toolchain "$OUT/toolchain-windows-x86_64.json"

# every program in the assets loads only Windows' own DLLs
CHECK="$WORK/check"
rm -rf "$CHECK" && mkdir -p "$CHECK"
for a in "$OUT"/*-windows-x86_64.tar.gz; do tar -xzf "$a" -C "$CHECK"; done
bad=0
for f in $(find "$CHECK" -name '*.exe' -o -name '*.dll'); do
  deps="$(objdump -p "$f" | sed -n 's/^\s*DLL Name: //p' | tr -d '\r')"
  for d in $deps; do
    case "$(echo "$d" | tr 'A-Z' 'a-z')" in
      kernel32.dll|user32.dll|advapi32.dll|ws2_32.dll|bcrypt.dll|bcryptprimitives.dll|ntdll.dll|shell32.dll|ole32.dll|msvcrt.dll|ucrtbase.dll|crypt32.dll|secur32.dll|iphlpapi.dll|dbghelp.dll|psapi.dll|userenv.dll|api-ms-win-*) ;;
      *) echo "release_windows: ${f#"$CHECK"/} needs $d, which Windows does not have"; bad=1 ;;
    esac
  done
done
[ "$bad" = 0 ] || exit 1
ls -la "$OUT"
