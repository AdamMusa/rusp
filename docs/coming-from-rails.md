# Coming from Rails

If you know Rails, you know almost all of Rusp. An app has the same
layout and the same pieces, written the same way: models with
validations, associations, scopes and callbacks; controllers with filters,
strong parameters, sessions and flash; ERB views with layouts, partials
and form helpers; `config/routes.rb` with resources and named route
helpers; migrations; jobs; mailers and mailboxes; channels. The
`ActiveRecord::Base`, `ActiveRecord::Migration`, `ActiveModel::*` and
`ActionController::Base` names you already type work as aliases of
Rusp's classes.

```ruby
class Post < ApplicationRecord
  has_many :comments, dependent: :destroy
  validates :title, presence: true
  scope :published, -> { where(published: true) }
end

class PostsController < ApplicationController
  before_action :set_post, only: [:show, :edit, :update, :destroy]

  def index
    @posts = Post.published.order(created_at: :desc).to_a
  end
end
```

What is new fits on this page: a few view features, the build that
turns the app into one native binary, what that build cannot compile,
how libraries come in, the `rusp` command, and the processes that keep
the app running.

## Components and slots

Partials take a block, and `yield :name` fills a named slot; class
components keep their state in instance variables and see every helper:

```ruby
# app/components/card_component.rb
class CardComponent < Rusp::Component
  def initialize(title:, tone: "info")
    @title = title
    @tone = tone
  end
end
```

```erb
<%# app/components/card_component.html.erb %>
<div class="card card-<%= @tone %>"><h3><%= @title %></h3><%= yield %><%= yield :actions %></div>

<%= render CardComponent.new(title: "Hello") do %>Body<% slot :actions do %><button>OK</button><% end %><% end %>
```

`rusp generate component Card title tone` writes the class and its
template. See [views-and-frontend.md](views-and-frontend.md#components-and-slots).

## Live components

A live component re-renders on the server and updates the page in place
over the WebSocket: its public methods are events (`rusp-click="inc"`),
`every 1000, :tick` runs one on a timer, and `Rusp::Live.broadcast`
reaches every mounted copy on every worker.

```ruby
# app/live/counter_live.rb
class CounterLive < Rusp::Live
  def mount(params)
    @count = params[:start].to_i
  end

  def inc(params)
    @count += (params[:by] || 1).to_i
  end
end
```

```erb
<%= live_render CounterLive, id: "counter", params: { start: 10 } %>
```

`rusp generate live Counter` writes one. Turbo Streams and Frames work as
well. See [views-and-frontend.md](views-and-frontend.md#live-components-rusplive).

## One native binary

Spinel compiles the app and the framework, ahead of time, into a single
executable:

```sh
rusp build        # writes bin/<app>
```

Deploying is copying that file to the server and running it under a
supervisor such as systemd; no Ruby installation, gems or system libraries
are needed there (SQLite is compiled in). `bin/<app> db:migrate`,
`db:rollback` and `db:seed` run on the server, and `SIGHUP` reloads a new
build with no downtime. See [deploy.md](deploy.md).

The price is the compile: `rusp build` is a whole-program build, and
`rusp server` rebuilds incrementally (or runs the app on Spinel's
interpreter, Fluxpinel, when it is built) on every change. See
[tooling.md](tooling.md#incremental-builds).

## What Spinel compiles, and what it refuses

Ordinary Ruby compiles: classes, modules, blocks, the model DSL, the
controller callbacks, `send(:literal_name)`. What has nothing to compile
to is code whose methods are made or looked up while the program runs:

* `eval`, `class_eval`/`module_eval` and `instance_eval` with a string;
* `define_method` and `define_singleton_method` at run time;
* `method_missing` and `respond_to_missing?`, so DSLs built on them;
* `send`/`public_send` with a computed name, `const_get`, `constantize`,
  `instance_variable_get`/`set`, `String#to_sym` on run-time strings,
  `ObjectSpace`, `class << obj`, relation `extending`.

`rusp build` refuses these in the app's code before compiling anything,
one line per use:

```
app/models/post.rb:12: define_method is runtime metaprogramming, which Spinel cannot compile (see docs/data-layer.md, "Limits of the data layer")
```

The Rails features that rely on them (attribute methods, dynamic
finders, association methods, callbacks by name, route helpers, template
lookup) are written out as plain Ruby by `rusp build` instead, so they work
as you expect. Some things work differently on purpose, such as dates
and times read as UTC strings and decimals as Floats: see
[data-layer.md](data-layer.md#limits-of-the-data-layer).

## Gems

A Rusp app has no Gemfile of Rails gems. Everything in the binary is
compiled by Spinel, so a library has to be code Spinel can compile: Ruby
without the runtime metaprogramming above, talking to the operating
system through Spinel's FFI rather than through a C extension. The
framework itself requires nothing but its own files.

What Rails apps get from gems, Rusp mostly has built in (authentication,
authorization, jobs and scheduling, the admin panel, pagination, file
storage, feature flags, telemetry). Services outside the core are
first-party integrations: S3, Google Cloud Storage, Azure, Redis, mail
providers, Sentry and more, in `lib/rusp/integrations/<name>/` today and
packaged as `gems/rusp-<name>` once Rusp has gems. `rusp build` compiles
one in only when the app names it. See [integrations.md](integrations.md).

## The rusp command

| Rails | Rusp |
|---|---|
| `rails new blog` | `rusp new blog` (`--api` for a JSON backend) |
| `rails server` | `rusp server` (rebuilds on every change; reloads on save with gem rusp_hot_reload) |
| `rails generate scaffold Post title:string` | `rusp generate scaffold Post title:string` |
| `rails db:migrate`, `db:rollback`, `db:seed` | `rusp db:migrate`, `db:rollback`, `db:seed` |
| `rails console` | `rusp console` (IRB on Fluxpinel, `--sandbox` too; gem rusp_console) |
| rubocop, brakeman | `rusp lint` (gem rusp_linter: what Spinel cannot compile, security basics, `--fix`) |
| `rails routes` | `rusp routes` |
| `rails test` | `rusp test` (`FILE:LINE`, `-n NAME`, `--seed N`; Minitest test files run unchanged) |
| `rails runner`, `rails credentials:edit` | `rusp runner`, `rusp credentials:edit` |
| | `rusp build` (the release binary), `rusp export` (a static site), `rusp doctor` |

See [tooling.md](tooling.md#the-cli) for every command.

## Presence and supervision

* **Presence**: `Rusp::Presence.track`, `update` and `list` on a channel
  keep who is connected, and every subscriber gets join and leave diffs.
  Entries live in memory, replicated across worker processes, with no
  database write per join. See [app-services.md](app-services.md#presence).
* **Channels** speak the Action Cable wire protocol, so Action Cable
  clients connect unchanged: see
  [views-and-frontend.md](views-and-frontend.md#websocket-channels).
* **Supervision**: the binary is its own process manager. A master
  process forks the workers (up to one per core by default, started as
  load grows and stopped when the server is idle) and a job runner, and
  restarts any that crashes, with backoff;
  a crash only affects the requests that worker was serving. There is no
  separate application server or job daemon to run. See
  [deploy.md](deploy.md#zero-downtime-deploys-sighup).

## Moving an existing app

The guide to moving an existing Rails app, `docs/migrating.md`, is not
in this checkout yet. Until it is: start from `rusp new`, copy models,
controllers, views, routes and migrations across, and let `rusp build`
point at the lines it cannot compile (`file:line`, as above).
