# inertia_rails, provided by Rusp (deprecated)

**Deprecated in 0.1.0.alpha6, removed in 0.1.0.alpha7.** Rusp runs the
inertia_rails gem itself: `gem install inertia_rails`, and `gem "inertia_rails"`
resolves to it. This package answers that line only where the gem is not
installed, with a build warning. Moving over: docs/views-and-frontend.md#inertia.

The [Inertia](https://inertiajs.com) page protocol for Rusp: controllers
pick a page component and its props, the official client adapters
(`@inertiajs/react`, `@inertiajs/vue3`, `@inertiajs/svelte`) render it.

```ruby
# Gemfile
gem "inertia_rails"
```

Rusp's Gemfile resolver satisfies that line with this directory
(`provides inertia_rails` in integration.rusp): `rusp gems:check` lists
it as provided by Rusp, nothing of the gem itself is fetched or compiled,
and an app whose Gemfile does not name it has none of this code.

```ruby
class PostsController < ApplicationController
  inertia_share appName: "Blog"               # every page
  inertia_share do                            # per request
    { user: current_user&.name }
  end

  def index
    render inertia: "Posts", props: {
      posts: Post.order(:id).map { |p| { id: p.id, title: p.title } },
      stats: -> { Stats.compute },             # evaluated only when sent
      report: InertiaRails.optional { Report.build }, # only on a partial reload that asks
      now: InertiaRails.always(Time.now.to_i)  # on every partial reload
    }
  end

  def create
    post = Post.new(title: params[:title])
    if post.save
      redirect_to posts_path
    else
      redirect_to new_post_path, inertia: { errors: post.errors }
    end
  end

  def destroy_session
    reset_session
    redirect_to root_path, inertia: { clear_history: true }
  end
end
```

## What it does

* the HTML shell on a first visit (the app's layout around the page's
  `<script data-page="app">` element and `<div id="app">`), the page
  object as JSON on a client visit (`X-Inertia: true`);
* the asset version: the frontend build's digest (`Rusp.asset_version`,
  set by `rusp build`), or the app's own (`Rusp.inertia version: "..."`,
  `InertiaRails.configure { |c| c.version = "..." }`,
  `RUSP_INERTIA_VERSION`); a client GET with another version gets 409 and
  `X-Inertia-Location`;
* partial reloads (`X-Inertia-Partial-Component`, `-Data`, `-Except`),
  lambda, optional and always props;
* errors for the next page: `redirect_to path, inertia: { errors: x }`
  (a record's errors as each attribute's messages, an Array; a Hash as
  it is), or `inertia_errors(x)` (each attribute's first message); the
  error bag of `X-Inertia-Error-Bag`;
* history: `redirect_to path, inertia: { clear_history: true }`,
  `encrypt_history` (configuration, or `render inertia: ..., encrypt_history: true`);
* a 302 answering a client's PUT, PATCH or DELETE becomes a 303;
  `inertia_location(url)` for an external redirect;
* the XSRF-TOKEN cookie the adapters send back as `X-XSRF-TOKEN`.

`redirect_to`'s `inertia:` option is read in its one-line forms,
`inertia: { errors: x }` and `inertia: { clear_history: x }` (the build
rewrites them to typed keywords: the `rewrite` lines of integration.rusp).
For both at once, call `inertia_errors(x)` and then
`redirect_to path, inertia: { clear_history: true }`.

## The InertiaRails namespace

An existing app's initializer and tests run unchanged:

```ruby
# config/initializers/inertia_rails.rb
InertiaRails.configure do |config|
  config.version = "2026-12-24"
  config.encrypt_history = true
  config.root_dom_id = "app"
  config.use_script_element_for_initial_page = true
end

# a test
get root_path, headers: { "X-Inertia" => "true", "X-Inertia-Version" => InertiaRails.configuration.version }
```

`InertiaRails.optional`, `InertiaRails.lazy` and `InertiaRails.always`
build props. Server-side rendering settings are accepted and do nothing.

## Settings

`Rusp.inertia version:, layout:, root:, initial_page: (:script or :attribute), encrypt_history:`
in config/app.rb or an initializer; `RUSP_INERTIA_VERSION` overrides the
version at run time.

## Tests

`ruby gems/inertia_rails/test/inertia_feature_test.rb` builds the fixture
app in test/app and drives it over HTTP.

## License

MIT, as Rusp.
