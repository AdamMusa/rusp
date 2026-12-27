#!/bin/sh
# script/install_test.sh on a stock Linux distribution, as root in its
# container image: only what Rusp's installation page asks for is added
# (Ruby, to install the gem, and a C compiler), plus curl, which the test
# fetches pages with. The prebuilt toolchain must then start with nothing
# else installed. Release CI runs it on Fedora, Arch, Debian stable,
# openSUSE Tumbleweed and AlmaLinux 8 (glibc 2.28, the oldest supported).
#
#   docker run --rm -v "$PWD:/w" -w /w fedora:latest sh script/install_test_distro.sh rusp-X.gem [ASSETS_DIR] [PORT]
set -eu
. /etc/os-release
echo "== $PRETTY_NAME"
case " $ID ${ID_LIKE:-} " in
  *" fedora "*|*" rhel "*)
    if grep -q '^VERSION_ID="8' /etc/os-release; then dnf -y -q module enable ruby:3.3; fi
    dnf -y -q install ruby rubygems rubygem-json gcc curl ;;
  *" arch "*)
    pacman -Syu --noconfirm --needed ruby rubygems gcc curl >/dev/null ;;
  *" debian "*|*" ubuntu "*)
    apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y ruby gcc libc6-dev curl >/dev/null ;;
  *suse*)
    zypper -n -q install ruby gcc curl gzip tar >/dev/null ;;
  *) echo "install_test_distro: no package list for $ID" >&2; exit 1 ;;
esac
# openSUSE's RubyGems names executables after the Ruby (rusp.ruby4.0) unless
# told otherwise; the test runs `rusp`, as `gem install --no-format-executable` names it
printf 'gem: --no-format-executable\n' > /etc/rusp-test-gemrc
export GEMRC=/etc/rusp-test-gemrc
ruby --version
cc --version | head -1
ldd --version 2>&1 | head -1
exec sh "$(dirname "$0")/install_test.sh" "$@"
