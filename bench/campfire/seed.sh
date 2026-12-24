#!/usr/bin/env bash
# Builds the verification seed (once-campfire-verification's bin/seed) natively on macOS, without
# Docker: the pinned public Rails app (90b3300) runs `bin/rails db:prepare` and
# `bin/rails runner fixtures/seeds/build.rb default` in production mode against a private Redis,
# with storage/db and storage/files pointed at a fresh data directory. The output layout is
# bin/seed's: OUTPUT/{db/production.sqlite3, storage/, labels.json, reference.env, source.json}.
#
#   bench/campfire/seed.sh [OUTPUT]     # default: $CAMPFIRE_PORTS/verification/fixtures/default
#
# Refuses to overwrite OUTPUT. Re-running after a success is a no-op error; the one-time setup
# steps (Ruby, bundle, assets) are skipped when already done.
#
# Environment:
#   CAMPFIRE_PORTS   the clone directory holding verification/ (default: found next to the main checkout)
#   SEED_REDIS_PORT  private redis-server port (default 31590)
set -euo pipefail

REVISION=90b330024dec3e757c79b6a7e6568f93da8e3148
RUBY_VERSION_WANTED=3.4.10
BUNDLER_VERSION_WANTED=4.0.13
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

if [ -z "${CAMPFIRE_PORTS:-}" ]; then
  for candidate in "$REPO/bench/campfire-ports" \
      "$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo /nonexistent/.git)")/bench/campfire-ports"; do
    if [ -d "$candidate/verification" ]; then CAMPFIRE_PORTS="$candidate"; break; fi
  done
fi
[ -d "${CAMPFIRE_PORTS:-}/verification" ] || { echo "seed.sh: set CAMPFIRE_PORTS to the directory holding verification/" >&2; exit 2; }
P="$(cd "$CAMPFIRE_PORTS" && pwd)"
VER="$P/verification"
RAILS="$P/rails-90b3300"
OUT="${1:-$VER/fixtures/default}"
REDIS_PORT="${SEED_REDIS_PORT:-31590}"
export PATH="$HOME/.rbenv/versions/$RUBY_VERSION_WANTED/bin:/opt/homebrew/opt/sqlite/bin:/opt/homebrew/bin:$PATH"
unset RUBYOPT RUBYLIB GEM_HOME GEM_PATH BUNDLE_GEMFILE BUNDLE_BIN_PATH RBENV_VERSION LDFLAGS CPPFLAGS

[ -e "$OUT" ] && { echo "seed.sh: output already exists: $OUT" >&2; exit 1; }

# -- The pinned reference app ----------------------------------------------------------------
if [ ! -f "$RAILS/.verification-revision" ]; then
  [ -e "$RAILS" ] && { echo "seed.sh: $RAILS exists without .verification-revision; remove it or write the marker" >&2; exit 1; }
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/once-campfire-XXXXXX")"
  git clone --quiet --no-checkout https://github.com/basecamp/once-campfire.git "$tmp/src"
  git -C "$tmp/src" checkout --quiet --detach "$REVISION"
  [ "$(git -C "$tmp/src" rev-parse HEAD)" = "$REVISION" ] || { echo "seed.sh: revision mismatch" >&2; exit 1; }
  rm -rf "$tmp/src/.git"
  echo "$REVISION" > "$tmp/src/.verification-revision"
  mv "$tmp/src" "$RAILS"
  rmdir "$tmp"
fi
[ "$(cat "$RAILS/.verification-revision")" = "$REVISION" ] || { echo "seed.sh: $RAILS is not $REVISION" >&2; exit 1; }
[ "$(cat "$RAILS/.ruby-version")" = "$RUBY_VERSION_WANTED" ] || { echo "seed.sh: unexpected .ruby-version" >&2; exit 1; }

# -- Ruby, gems, assets (one-time) -------------------------------------------------------------
# ruby-build 20260616 (Homebrew) predates 3.4.10; build from the upstream definition. Use Apple's
# clang/strip: with Homebrew LLVM first on PATH, llvm-strip leaves libruby.3.4.dylib with a
# "mis-aligned LINKEDIT string pool" that ld rejects when linking the extensions.
if [ ! -x "$HOME/.rbenv/versions/$RUBY_VERSION_WANTED/bin/ruby" ]; then
  def="$(mktemp -d)/$RUBY_VERSION_WANTED"
  cat > "$def" <<'DEF'
install_package "openssl-3.5.9" "https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz#603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a" openssl --if needs_openssl:1.0.2-4.x.x
install_package "ruby-3.4.10" "https://cache.ruby-lang.org/pub/ruby/3.4/ruby-3.4.10.tar.gz#ecee2d072a14f2d14347dd56dfd8fe5c3130abf5117bfaacbda0f4ef9cc429ec" enable_shared standard
DEF
  env -u LDFLAGS -u CPPFLAGS PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin CC=/usr/bin/clang \
    RUBY_CONFIGURE_OPTS="--with-openssl-dir=/opt/homebrew/opt/openssl@3" MAKE_OPTS=-j4 \
    ruby-build "$def" "$HOME/.rbenv/versions/$RUBY_VERSION_WANTED"
fi
cd "$RAILS"
gem list -i bundler -v "$BUNDLER_VERSION_WANTED" >/dev/null || gem install --no-document bundler -v "$BUNDLER_VERSION_WANTED"
# The Dockerfile's bundle settings (BUNDLE_DEPLOYMENT=1, BUNDLE_WITHOUT=development), gems inside the app.
export BUNDLE_DEPLOYMENT=1 BUNDLE_PATH="$RAILS/vendor/bundle" BUNDLE_WITHOUT=development
# Native extensions build with Apple clang (see above), not a Homebrew LLVM earlier on PATH.
bundle check >/dev/null 2>&1 || PATH="$HOME/.rbenv/versions/$RUBY_VERSION_WANTED/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" bundle install --jobs 4
# The image precompiles assets; the seed's mention partial renders through the asset pipeline.
[ -f public/assets/.manifest.json ] || RAILS_ENV=production SECRET_KEY_BASE_DUMMY=1 bin/rails assets:precompile

# -- Data directory, credentials, private Redis ------------------------------------------------
mkdir -p "$(dirname "$OUT")"
DATA="$(mktemp -d "$(dirname "$OUT")/.seed-XXXXXX")"
REDIS_PID=""
cleanup() {
  [ -n "$REDIS_PID" ] && kill "$REDIS_PID" 2>/dev/null && wait "$REDIS_PID" 2>/dev/null
  for link in db files; do [ -L "$RAILS/storage/$link" ] && rm "$RAILS/storage/$link"; done
  rm -rf "$DATA"
}
trap cleanup EXIT
mkdir -p "$DATA/db" "$DATA/storage"

# The Docker run mounts DATA/db at /rails/storage/db and DATA/storage at /rails/storage/files;
# config/database.yml and config/storage.yml use those paths under Rails.root.
mkdir -p "$RAILS/storage"
for link in db files; do
  # config/initializers/storage_paths.rb creates empty real directories (e.g. during assets:precompile).
  [ -d "$RAILS/storage/$link" ] && [ ! -L "$RAILS/storage/$link" ] && rmdir "$RAILS/storage/$link" 2>/dev/null || true
  if [ -e "$RAILS/storage/$link" ] && [ ! -L "$RAILS/storage/$link" ]; then
    echo "seed.sh: $RAILS/storage/$link is a real directory; refusing to replace it" >&2; exit 1
  fi
done
ln -sfn "$DATA/db" "$RAILS/storage/db"
ln -sfn "$DATA/storage" "$RAILS/storage/files"

# bin/seed's credentials, generated the same way.
ruby -ropenssl -rsecurerandom -e '
  key = OpenSSL::PKey::EC.generate("prime256v1")
  {
    "SECRET_KEY_BASE" => SecureRandom.hex(64),
    "VAPID_PUBLIC_KEY" => [key.public_key.to_octet_string(:uncompressed)].pack("m0").tr("+/", "-_"),
    "VAPID_PRIVATE_KEY" => [key.private_key.to_s(2).rjust(32, "\0")].pack("m0").tr("+/", "-_"),
    "VERIFICATION_PASSWORD" => SecureRandom.hex(16),
    "VERIFICATION_BENDER_TOKEN" => SecureRandom.hex(16),
    "VERIFICATION_DEPLOY_TOKEN" => SecureRandom.hex(16),
    "VERIFICATION_OLD_TOKEN" => SecureRandom.hex(16)
  }.each { |name, value| puts "#{name}=#{value}" }' > "$DATA/credentials"
cat "$VER/fixtures/reference.env" "$DATA/credentials" > "$DATA/reference.env"
rm "$DATA/credentials"
chmod 600 "$DATA/reference.env"

if (exec 3<>"/dev/tcp/127.0.0.1/$REDIS_PORT") 2>/dev/null; then
  echo "seed.sh: port $REDIS_PORT is in use (set SEED_REDIS_PORT)" >&2; exit 1
fi
redis-server --port "$REDIS_PORT" --bind 127.0.0.1 --save '' --appendonly no --daemonize no --logfile /dev/null --dir "$DATA" &
REDIS_PID=$!
for _ in $(seq 1 100); do redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1 && break; sleep 0.1; done

# -- Build ---------------------------------------------------------------------------------------
(
  set -a
  # shellcheck disable=SC1091
  . "$DATA/reference.env"
  set +a
  export RAILS_LOG_LEVEL=warn REDIS_URL="redis://127.0.0.1:$REDIS_PORT/0"
  bin/rails db:prepare
  bin/rails runner "$VER/fixtures/seeds/build.rb" default
)

mv "$DATA/db/labels.json" "$DATA/labels.json"
result="$(sqlite3 -readonly "$DATA/db/production.sqlite3" "PRAGMA integrity_check;")"
[ "$result" = "ok" ] || { echo "seed.sh: invalid fixture: $result" >&2; exit 1; }
ruby -rjson -rdigest -e '
  data, revision = ARGV
  File.write(File.join(data, "source.json"), JSON.pretty_generate(
    repository: "https://github.com/basecamp/once-campfire", revision: revision, image: nil,
    built: "natively by bench/campfire/seed.sh (no Docker): ruby #{RUBY_VERSION}, #{RUBY_PLATFORM}",
    seed_sha256: Digest::SHA256.file(File.join(data, "db/production.sqlite3")).hexdigest) + "\n")
  labels = JSON.parse(File.read(File.join(data, "labels.json")))
  missing = %w[rooms.watercooler rooms.hq messages.busy_060 emails.david passwords.all avatar_tokens.jason].reject { |key| labels.key?(key) }
  abort "labels.json lacks #{missing.join(", ")}" unless missing.empty?' "$DATA" "$REVISION"
cp -R "$DATA" "$OUT"
echo "$OUT"
