#!/bin/sh
# Builds the libraries Fluxpinel links as static archives into PREFIX, so
# the release's Fluxpinel loads on a machine that has none of them:
#
#   libffi     the FFI of Spinel's interpreter
#   OpenSSL    the openssl package (`require "openssl"` under rusp server)
#   libxcrypt  crypt(3) for String#crypt (Linux; macOS has it in libSystem)
#
#   sh script/release_static_deps.sh PREFIX
#
# Each source is a pinned release, checked against its sha256 before it is
# unpacked. PREFIX/lib then holds only .a files (no shared library a link
# could pick instead). Run by script/release_build.sh; nothing is
# installed outside PREFIX. A PREFIX with the stamp of these versions is
# reused as it is.
set -eu
PREFIX="$1"
LIBFFI=3.5.2
LIBFFI_SHA=f3a3082a23b37c293a4fcd1053147b371f2ff91fa7ea1b2a52e335676bac82dc
OPENSSL=3.5.10
OPENSSL_SHA=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
XCRYPT=4.4.38
XCRYPT_SHA=80304b9c306ea799327f01d9a7549bdb28317789182631f1b54f4511b4206dd6
OS="$(uname -s)"
STAMP="libffi-$LIBFFI openssl-$OPENSSL libxcrypt-$XCRYPT $OS $(uname -m) ${MACOSX_DEPLOYMENT_TARGET:-}"
if [ "$(cat "$PREFIX/.stamp" 2>/dev/null)" = "$STAMP" ]; then
  echo "static libraries: $PREFIX is up to date ($STAMP)"
  exit 0
fi
rm -rf "$PREFIX"
mkdir -p "$PREFIX"
SRC="$(mktemp -d "${TMPDIR:-/tmp}/rusp-static.XXXXXX")"
trap 'rm -rf "$SRC"' EXIT
JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
fetch() { # URL SHA256 -> unpacked into $SRC, prints the directory
  f="$SRC/$(basename "$1")"
  curl -fsSL --retry 5 --retry-delay 5 -o "$f" "$1"
  have="$(sha256 "$f")"
  [ "$have" = "$2" ] || { echo "release_static_deps: $(basename "$1"): sha256 $have, expected $2" >&2; exit 1; }
  tar -xf "$f" -C "$SRC"
}

echo "== libffi $LIBFFI"
fetch "https://github.com/libffi/libffi/releases/download/v$LIBFFI/libffi-$LIBFFI.tar.gz" "$LIBFFI_SHA"
(cd "$SRC/libffi-$LIBFFI" &&
  ./configure --prefix="$PREFIX" --libdir="$PREFIX/lib" --disable-shared --enable-static --with-pic \
    --disable-docs --disable-multi-os-directory >/dev/null &&
  make -j"$JOBS" >/dev/null && make install >/dev/null)

echo "== OpenSSL $OPENSSL"
fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL/openssl-$OPENSSL.tar.gz" "$OPENSSL_SHA"
# /etc/ssl: where Linux distributions and macOS keep the CA certificates
# (cert.pem, certs/); SSL_CERT_FILE and SSL_CERT_DIR still override it
(cd "$SRC/openssl-$OPENSSL" &&
  ./Configure --prefix="$PREFIX" --libdir=lib --openssldir=/etc/ssl no-shared no-tests no-docs no-apps no-module >/dev/null &&
  make -j"$JOBS" build_libs >/dev/null && make install_dev >/dev/null)

if [ "$OS" = Linux ]; then
  echo "== libxcrypt $XCRYPT"
  fetch "https://github.com/besser82/libxcrypt/releases/download/v$XCRYPT/libxcrypt-$XCRYPT.tar.xz" "$XCRYPT_SHA"
  (cd "$SRC/libxcrypt-$XCRYPT" &&
    ./configure --prefix="$PREFIX" --libdir="$PREFIX/lib" --disable-shared --enable-static --with-pic \
      --disable-werror >/dev/null &&
    make -j"$JOBS" >/dev/null && make install >/dev/null)
fi

# only archives: a shared library left here would be linked instead
find "$PREFIX/lib" \( -name '*.so*' -o -name '*.dylib' -o -name '*.la' \) -exec rm -f {} +
printf '%s' "$STAMP" > "$PREFIX/.stamp"
ls -la "$PREFIX/lib"
