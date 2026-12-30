#!/bin/sh
# Writes test/fixtures/rails_parity/rails.txt: examples/rails_parity's
# ActiveRecord script (app/models/parity_script.rb) run by a real Rails 8.1
# app with the same models, migrations and seeds.
#
#   test/fixtures/rails_parity/regen.sh [/path/to/scratch]
#
# Needs Ruby with the rails (8.1) and sqlite3 gems installed. The Rails app
# is made in a scratch folder, never in the repository.
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
APP="$ROOT/examples/rails_parity"
WORK="${1:-$(mktemp -d)}"
cd "$WORK"
[ -d rails_ar ] || rails new rails_ar --minimal --skip-bundle --skip-git --skip-test --skip-system-test \
  --skip-docker --skip-kamal --skip-thruster --skip-solid --skip-rubocop --skip-brakeman --skip-ci \
  --skip-javascript --skip-asset-pipeline > /dev/null
cd rails_ar
bundle install --local > /dev/null
rm -rf db/migrate storage/development.sqlite3*
mkdir -p db/migrate
cp "$APP"/db/migrate/*.rb db/migrate/
cp "$APP"/db/seeds.rb db/seeds.rb
for f in "$APP"/app/models/*.rb; do
  case "$(basename "$f")" in parity_sql.rb) ;; *) cp "$f" app/models/ ;; esac
done
cp "$ROOT/test/fixtures/rails_parity/parity_sql.rb" app/models/parity_sql.rb
bin/rails db:migrate > /dev/null
bin/rails db:seed > "$ROOT/test/fixtures/rails_parity/rails.txt"
echo "wrote test/fixtures/rails_parity/rails.txt (Rails $(bin/rails -v | cut -d' ' -f2))"
