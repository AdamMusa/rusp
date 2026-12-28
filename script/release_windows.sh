#!/bin/sh
# The Windows release build (windows-x86_64), run in MSYS2's UCRT64 shell:
# Spinel at the pin built with MinGW-w64 gcc against the UCRT (Spinel's
# win32.mk: programs link statically, so neither spinel.exe nor an app
# built with it needs a MinGW DLL), Fluxpinel when it builds, and SQLite,
# with toolchain-windows-x86_64.json. The rusp command is not an asset on
# Windows. Then every .exe is checked to load only system DLLs.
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
# Fluxpinel (rusp server's interpreter) is not ported to Windows yet: when
# it does not build, the asset goes without it and the development commands
# run a compiled build (docs/windows.md)
(cd "$SP" && make fluxpinel) || echo "release_windows: Fluxpinel did not build; the Windows Spinel goes without it" >&2

ruby "$ROOT/script/release_toolchain.rb" --spinel "$SP" --no-framework --no-cli \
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
