#!/bin/sh
# The Linux release build, run as root inside the manylinux_2_28 container
# (AlmaLinux 8, glibc 2.28, a current GCC from gcc-toolset): what was built
# against glibc 2.28 runs on every newer one, so the binaries start on any
# mainstream distribution of the last years.
#
#   docker run --rm -v "$PWD:/w" -w /w quay.io/pypa/manylinux_2_28_$(uname -m) sh script/release_linux.sh pkg
#
# Installs the build's tools in the container, then runs
# script/release_build.sh OUT.
set -eu
dnf -y -q module enable ruby:3.3
# (perl with all its core modules: OpenSSL's and libxcrypt's build scripts use them)
dnf -y -q install ruby rubygems rubygem-json git-core patch xz which file pkgconf-pkg-config perl perl-IPC-Cmd
# Only the static archives of script/release_static_deps.sh may satisfy
# -lffi, -lssl and -lcrypto: no development package of the system's own.
dnf -y -q remove libffi-devel openssl-devel >/dev/null 2>&1 || true
git config --global --add safe.directory '*'

# cc and gcc compile position-independent code and link position-independent
# executables, as the distributions' compilers do by default: the runtime
# archives Spinel ships are linked into the user's programs by that default
# compiler, which refuses objects built otherwise. gcc-toolset leaves it off.
GCC="$(command -v gcc)"
mkdir -p /usr/local/rusp-cc
for n in cc gcc; do
  printf '#!/bin/sh\nexec %s -fPIE -pie "$@"\n' "$GCC" > "/usr/local/rusp-cc/$n"
  chmod +x "/usr/local/rusp-cc/$n"
done
export PATH="/usr/local/rusp-cc:$PATH"
gcc --version | head -1
ldd --version | head -1
exec sh "$(dirname "$0")/release_build.sh" "$@"
