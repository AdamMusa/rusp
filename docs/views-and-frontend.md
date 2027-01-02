# Views, frontend and mail

ERB templates, layouts, partials, helpers, forms, i18n, mailers and Turbo
work as the Rails Guides describe them ([Layouts and Rendering](https://guides.rubyonrails.org/layouts_and_rendering.html),
[Form Helpers](https://guides.rubyonrails.org/form_helpers.html),
[Action Mailer](https://guides.rubyonrails.org/action_mailer_basics.html),
[I18n](https://guides.rubyonrails.org/i18n.html)). This page covers what
Rusp adds (components with slots, live components, Markdown, syntax
highlighting, WebSocket channels) and what differs. Everything is compiled ahead of time: `rusp build` turns
templates into Ruby methods and writes every name-based lookup (templates,
partials, live classes, event handlers, mail previews, translations) as
plain generated code, so the app never looks a method up by a computed name
and never parses YAML or ERB at run time.

The example app `examples/ui` uses every feature below; `test/views_feature_test.rb`
drives it as a black box.

```
app/views/**/*.html.erb           pages, layouts (layouts/), partials (_name)
app/views/**/*.text.erb           plain-text templates (mail), not HTML-escaped
app/views/**/*.turbo_stream.erb   Turbo Stream templates (render_turbo_stream)
app/components/*_component.rb     view components (+ *_component.html.erb)
app/live/*_live.rb                live components (+ *_live.html.erb)
app/mailers/*.rb                  mailers; app/mailers/previews/*_preview.rb
config/locales/*.yml              translations
public/                           static files, embedded and fingerprinted
```

## Templates

Templates, layouts, `content_for`, partials (with locals, strict locals,
collections, counters and spacer templates) and `render layout:` work as in
Rails, with these differences:

* Templates are `.html.erb`, `.text.erb` (mail) and `.turbo_stream.erb`.
* A partial gets a local variable for each key that some `render`,
  `locals:`, `turbo_stream.*` or `broadcast_*` call in the app passes (the
  build scans for them); a key that only ever travels through a variable
  (`render "x", **opts`) is still in `locals[:key]`, or declare it with a
  strict-locals comment (`<%# locals: (label:, tone: "neutral") -%>`).
* Shared view helpers are methods on `Rusp::Controller` (a file in
  `app/helpers` reopening it).

### Components and slots

Partial components take a block; `yield` emits it and `yield :name` a named
slot:

```erb
<%# app/views/components/_panel.html.erb %>
<div class="panel"><h3><%= title %></h3><%= yield %><footer><%= yield :footer %></footer></div>

<%= render "components/panel", title: "Stats" do %>
  Body
  <% slot :footer do %>Updated now<% end %>
<% end %>
```

Class components keep their state in instance
variables and see every helper:

```ruby
# app/components/card_component.rb
class CardComponent < Rusp::Component
  def initialize(title:, tone: "info")
    @title = title
    @tone = tone
  end

  def render?          # optional
    !@title.empty?
  end
end
```

```erb
<%# app/components/card_component.html.erb %>
<div class="card card-<%= @tone %>"><h3><%= @title %></h3><%= yield %><%= yield :actions %></div>

<%= render CardComponent.new(title: "Hello") do %>Body<% slot :actions do %><button>OK</button><% end %><% end %>
```

`render layout: "boxed" do ... end` wraps the block in a partial
(`_boxed.html.erb` yields it); `render "card", layout: "boxed"` wraps a
partial in another.

### Fragment caching

`cache` and `render partial:, collection:, cached: true` work as in Rails
([Caching guide](https://guides.rubyonrails.org/caching_with_rails.html#fragment-caching)):
recyclable keys (`cache_key` plus `cache_version`), nesting and `touch:`
cascades. Differences: the key also holds a digest of all of `app/` (not
of each template and its partials), the template and line of the block,
and the locale; the session's CSRF token is cut out of a kept fragment and
each hit puts its own viewer's token back. Fragments live in `Rusp.cache`
([caching.md](caching.md)).

### JSON templates (Jbuilder)

`app/views/<controller>/<action>.json.jbuilder` and `_partial.json.jbuilder`
are compiled like ERB templates ([Jbuilder's
README](https://github.com/rails/jbuilder), what `rails generate scaffold`
writes): `json.extract! record, :a, :b` and `json.(record, :a, :b)`,
`json.key value`, `json.key do ... end`, `json.key collection do |x| ... end`,
`json.key record_or_collection, :a, :b`,
`json.key record_or_collection, partial: "users/user", as: :user`,
`json.array!` (with a block, attribute names, `partial:` and `as:`, or a
plain array), `json.partial! "products/product", product: @product` and
its `collection:`, `object:` and `locals:` forms, `json.set!`,
`json.merge!`, `json.child!`, `json.nil!`, `json.ignore_nil!` and
`json.key_format! camelize: :lower`. The document is the one the jbuilder
gem builds, key order included (`test/jbuilder_test.rb` renders every
form with both): a block that sets nothing leaves its key out, `nil` given
to a partial is `[]`, `json.merge!` merges deeply, and a Time, or a
datetime column read by `extract!`, is ISO 8601 with milliseconds
(`"2026-01-02T03:04:05.000Z"`).

A `.json` path, a `format.json` branch (`render :show, status: :created,
location: @product`, or no block) or an Accept of `application/json`
renders the action's JSON template; `/products` in a browser still renders
its HTML one. A partial gets one local, its object (named after the
partial, or by `as:`). `json.cache!` runs its block (JSON fragments are
not cached yet). Each `json.name` is compiled to a call by name
(`json.set!("name", ...)`): no `method_missing`, so a statement is one
line. No gem is needed (`rusp convert` removes the `jbuilder` line).

## Helpers

The view helpers Rusp has (each as in Rails unless noted). Every module
of `app/helpers` is in every view too, as in Rails (`rusp build` mixes
them into ApplicationController, so an app's helper wins over a built-in
one of the same name).

| Group | Helpers |
|---|---|
| Numbers | `number_to_currency(n, unit:, precision:, delimiter:, separator:, format:)` (locale-aware), `number_to_human_size`, `number_with_precision(n, precision:, delimiter:, strip_insignificant_zeros:)`, `number_to_percentage`, `number_with_delimiter` |
| Dates | `distance_of_time_in_words(from, to, include_seconds:)`, `time_ago_in_words`, `l(time_or_date, format: :long)` — values may be `Time` or the `"YYYY-MM-DD HH:MM:SS"` strings records store |
| Records & URLs | `dom_id(record, prefix)`, `dom_class`, `url_for(record / [parent, child] / string)`, `current_page?(path)`, `link_to` (also with a block), `button_to`, `mail_to(email, name, subject:, body:, cc:)`, named route helpers |
| Text | `truncate`, `excerpt(text, phrase, radius:)`, `highlight(text, phrases, highlighter:)`, `simple_format`, `pluralize`, `cycle(...)`/`reset_cycle`, `strip_tags`, `sanitize(html, tags:, attributes:)` (allowlist; drops scripts, event handlers, `javascript:` URLs), `auto_link` |
| Tags | `tag.div("x", class: ["a", {"b" => cond}], data: {turbo_frame: "_top"}, hidden: false)`, `<%= tag.section(id: "x") do %>...<% end %>`, `tag(:br)`, `content_tag` (also with a block), `class_names` / `token_list`, `button_tag` |
| Assets | `stylesheet_link_tag "app"`, `javascript_include_tag "app", type: "module"`, `image_tag "logo.svg", alt:, size: "32x32"`, `asset_path`, `rusp_javascript_tag`, `turbo_include_tag` |
| Forms | `form_with model:, url:, scope:, method:, multipart: true, class:, id:, data:`; `model: [@post, @comment]` posts to the nested path; `form_for(@post)`, `form_for(record, as:, url:, html: { method:, class: })`, `form_for(:search, url:)` |
| Blocks | `capture { ... }`, `content_tag(:div, class: "x") { ... }`, `link_to(url, **opts) { ... }`, `tag.section(...) { ... }`, `safe_join(parts, sep)`; a helper of the app's own that takes a block (`def card(title, &block) ... capture(&block) ... end`) is called from a template as in Rails: `<%= card "Recent" do %>...<% end %>` |
| Pagination | `paginate(collection, param: "page", window: 2)` for anything with `current_page` and `total_pages` (`Rusp::PageInfo.new(current_page:, total_pages:)` is one); other query parameters are kept; labels from `views.pagination.*` |

### Form builder

The builder's fields: `text_field`, `text_area`, `password_field`,
`email_field`, `telephone_field`, `url_field`, `search_field`,
`number_field`, `range_field`, `color_field`, `date_field`, `time_field`,
`datetime_field`, `file_field`, `hidden_field`, `check_box`,
`radio_button`, `select`, `collection_select`, `label`, `submit`,
`rich_text_area`, nested `fields_for` (with `index:`), and `errors` / `error`
for messages. `submit` (and `submit_tag` outside a builder) writes Rails'
`<input type="submit" name="commit" value="Create Post">`; `button` writes a
`<button>`. Fields with errors get `aria-invalid="true"`; `f.error :attr`
renders `<div class="field-error">Name can't be blank</div>`. Not there yet:
`form_tag` and the `*_tag` field helpers, `collection_check_boxes`,
`collection_radio_buttons`, `grouped_collection_select`, `date_select`,
`time_select`, month and week fields.

### Rich text

```ruby
class Article < ApplicationRecord
  has_rich_text :content          # a text column holding HTML
end
```

```erb
<%= stylesheet_link_tag "rusp-rich-text" %><%= javascript_include_tag "rusp-rich-text" %>
<%= f.rich_text_area :content, placeholder: "Write something" %>
<%= rich_text @article.content %>
```

Rich text, stored in the model's own column: `has_rich_text`
makes the column's HTML pass the sanitizer's allowlist on every
assignment (`sanitize` defaults: no scripts, event handlers or
`javascript:` URLs), so what is stored is safe to render;
`rich_text(html)` sanitizes again on the way out and marks it safe.
`rich_text_area` is a toolbar (bold, italic, heading, lists, quote, code,
link, undo) over a contenteditable area that keeps the form's field in
step (`rusp-rich-text.js`, a few dozen lines, embedded only when a view
uses it); without JavaScript it is a textarea of the HTML. Not built in:
Trix's attachments inside the text (attach files to the record instead)
and its editing features beyond those buttons.

### Markdown

```erb
<%= markdown(@post.body) %>                  <%# HTML, safe to emit %>
```

```ruby
doc = Rusp::Markdown::Document.new(source,
        links: { "deploy.md" => "/guides/deploy" },          # relative targets -> URLs (#fragments kept)
        base_url: "https://github.com/me/app/blob/main/docs/", # other relative targets resolve here
        anchors: true)                                        # a "#" link in each heading
doc.html       # the HTML
doc.title      # the text of the first level-1 heading
doc.headings   # each Heading's level, text, anchor (its id) and html: a table of contents
Rusp::Markdown.render(source)                # just the HTML
```

`Rusp::Markdown` (`lib/rusp/view/markdown.rb`) is a small renderer
written in Rusp's own Ruby, loaded only by apps that mention it. It
renders headings (each with a GitHub-style id, so `page.md#some-heading`
links keep working), paragraphs and hard line breaks, nested bullet and
ordered lists, tables with column alignment, fenced code blocks with a
language label (`<div class="code-block" data-lang="ruby">`), highlighted
when Rusp::Highlight knows the language (below), indented
code blocks, block quotes, horizontal rules, inline code, links, images,
autolinks, emphasis, strong text, strikethrough and backslash escapes.

It is safe for text users write: everything that is not Markdown syntax
is HTML-escaped, raw HTML included (it shows as text), attribute values
are escaped, and a link or image keeps its URL only when it is relative,
a `#fragment`, or `http`, `https` or `mailto` (a `javascript:` or
`data:` link renders as its text). Not supported: reference-style links,
setext (underlined) headings, footnotes and task lists.
`test/unit/markdown_test.rb` covers each construct and the escaping.

### Syntax highlighting

```erb
<%= highlight(@snippet.code, :ruby) %>       <%# escaped code with token spans (a SafeString) %>
```

```ruby
Rusp::Highlight.html(code, "yaml")            # the same, as a String
```

`Rusp::Highlight` (`lib/rusp/view/highlight.rb`) highlights on the server,
with no JavaScript: Ruby (keywords, strings and their `#{}`
interpolation, symbols and hash keys, constants, numbers, comments,
`@ivars`, `@@cvars` and `$globals`, regexps, `%w[]` literals, heredocs),
ERB (its tags, with the Ruby inside highlighted, in HTML), JavaScript and
TypeScript, shell, SQL, YAML, JSON, HTML and CSS. Other languages come
back escaped, without markup. Tokens are `<span>`s with short classes
for a stylesheet to colour: `tok-kw` (keyword), `tok-str` (string,
regexp), `tok-com` (comment), `tok-num`, `tok-sym` (symbol, hash key),
`tok-const`, `tok-var`, `tok-fn` (function or method name), `tok-op`,
`tok-tag` (HTML tag, ERB delimiter) and `tok-attr` (attribute, key).
`highlight(text, phrases)` with phrases still marks phrases.

The input is never markup: every byte is HTML-escaped and appears once in
the output, and the only tags written are those spans.
`test/unit/highlight_test.rb` checks this for hostile and random input in
every language. Each language is one forward pass over the bytes with no
regexps, so time grows linearly with the code; an unterminated string or
comment runs to the end instead of being searched for again.

## i18n

`config/locales/*.yml`, `t` (interpolation, pluralization, lazy `.keys`,
`default:`, `*_html` keys), `l`, `I18n.t` / `I18n.l` / `I18n.locale` work
as in Rails. Differences:

* `rusp build` flattens the YAML into one table compiled into the binary
  (`tmp/rusp/locales.rb`); YAML is never parsed at run time.
* Plural rules: English-like, French and Portuguese, and Japanese,
  Chinese and Korean forms. A plural key resolves in the first locale that
  has it.
* Lookup falls back from `pt-BR` to `pt`, then the default locale, then
  Rusp's built-in English (formats, `distance_in_words`, number units).
* `self.locale = params[:locale]` in a controller sets the locale for the
  request; `Rusp.with_locale(:fr) { ... }` for a block (jobs, mail).
* A missing key renders as `<span class="translation_missing" title="translation missing: fr.x">X</span>`
  in views and `"translation missing: fr.x"` elsewhere.

## WebSocket channels

Channels speak the Action Cable wire protocol (the `actioncable-v1-json`
subprotocol), so Action Cable clients, `@rails/actioncable` in the browser
or any other client of that protocol, connect unchanged. The channel API
is the Rails one:

```ruby
# config/routes.rb
cable "/cable"

# app/channels/chat_channel.rb
class ChatChannel < Rusp::Channel
  def subscribed
    reject if room.empty?
    stream_from "chat:#{room}"            # or stream_for record
  end

  def unsubscribed
  end

  # perform("speak", { body: "..." }) from the client
  def speak(data)
    transmit({ "ok" => true })            # to this subscriber only
    Rusp.broadcast("chat:#{room}", { "body" => data["body"].to_s })
  end

  private

  def room
    params[:room].to_s
  end
end
```

`subscribed`, `unsubscribed`, `reject`, `stream_from`, `stream_for`,
`stop_all_streams`, `transmit`, `receive`, `params` and `connection` work
as they do in Rails; `rusp generate channel Chat speak` writes one.
`Rusp.broadcast(stream, message)` reaches every subscriber of the stream
on every worker, and on other servers through the database or Redis
adapters ([app-services.md](app-services.md#broadcasts-across-servers-database-adapter)).

The server is an event-loop WebSocket server in the spirit of Bun's: the
WebSocket connections live on the same non-blocking loops as HTTP, a
broadcast frame is built once per identifier and shared by every
subscriber's socket, and writes are corked, gathered during a pass of the
event loop so each socket gets one `write` at its end.
[performance-websockets.md](performance-websockets.md) describes the
message path and has the measured results (echo, fan-out to 100 to
10,000 subscribers, memory per socket), and [benchmarks.md](benchmarks.md)
the method.

## Turbo

Turbo 8 is vendored (MIT, 37signals; `lib/rusp/assets/turbo.min.js`, the
turbo-rails build, license alongside). A new app loads it as a Rails 8 app
does: `config/importmap.rb` pins `"@hotwired/turbo-rails"` to it and
`app/javascript/application.js` imports it. `rusp new --skip-hotwire` leaves
Turbo and Stimulus out; `--skip-javascript` leaves out the import map too.

### Turbo Drive and hover prefetch

With Turbo imported, clicking a link of the same site fetches the next page
and swaps its `<body>` (and merges its `<head>`) without reloading the
page: scripts and styles stay loaded, and the browser's back and forward
buttons work. A form submits the same way. A page that takes longer than
half a second shows Turbo's progress bar at the top.

Turbo also prefetches: when the pointer rests on a link for a moment
(touchstart on a phone), it fetches that page, so the click shows it at
once. A prefetch request carries `X-Sec-Purpose: prefetch`, and
`request.prefetch?` is true for it (also for a browser's own
speculation-rules prefetch, `Sec-Purpose`). A GET action that changes
something (marks a notification read, counts a view) should do that only
when `!request.prefetch?`, or its links should not be prefetched:

```erb
<meta name="turbo-prefetch" content="false">         <%# no prefetch on this page %>
<%= link_to "Report", report_path, data: { turbo_prefetch: false } %>
<div data-turbo-prefetch="false"> ...links... </div>  <%# none of the links inside %>
<%= link_to "Download", file_path, data: { turbo: false } %>   <%# a full page load %>
```

What the server does for Turbo Drive is what Rails does, and the
generators write it:

* A form that fails validation answers 422 with the form again
  (`render :new, status: :unprocessable_entity`); Turbo shows it in place.
  A 200 answer to a form submission is not shown.
* After a successful POST, PATCH or DELETE, redirect: `redirect_to @post`
  for a create, `status: :see_other` (303) after an update or a destroy, so
  the browser follows with a GET.
* `link_to "Delete", @post, data: { turbo_method: :delete, turbo_confirm: "Sure?" }`
  sends a DELETE with the page's CSRF token (`csrf_meta_tags` in the
  layout); `method: :delete` writes the same `data-turbo-method`.
  `button_to "Delete", @post, method: :delete` is a form, which works with
  and without Turbo; `confirm: "Sure?"` asks first,
  `form: { data: { turbo_confirm: "Sure?" } }` asks through Turbo, and
  `form_class:` and the button's own options (`class:`, `data:`) go where
  their names say.
* `"data-turbo-track": "reload"` on the stylesheet (the import map has it
  already) reloads the page fully when a deploy changes it.

### Streams, frames and broadcasts

Without Turbo,
`rusp_javascript_tag` (Rusp's own client) applies `<turbo-stream>` elements,
subscribes `<turbo-cable-stream-source>`, and submits forms marked
`data-rusp-stream` with `fetch`; `turbo_include_tag` loads the vendored
Turbo on a page without the import map. Streams, frames and broadcasts work
as with turbo-rails, with these differences:

* Respond in `respond_to` with `format.turbo_stream` (the action's
  `.turbo_stream.erb` template, or a block), with
  `render turbo_stream: turbo_stream.replace(...)` (one action or a list),
  or with `render_turbo_stream` (a list of `turbo_stream.*` actions, or the
  template). A Turbo form submission asks for a stream first, so
  `format.turbo_stream` wins over `format.html` for it wherever it is
  declared, and `request.format` is `:turbo_stream`; a client that accepts
  anything (`*/*`) gets the first format declared, so declare
  `format.html` first. `turbo_stream_request?` tests the Accept header.

  ```ruby
  def create
    @message = Message.new(message_params)
    respond_to do |format|
      if @message.save
        format.html { redirect_to messages_path, status: :see_other }
        format.turbo_stream { render turbo_stream: turbo_stream.append("messages", @message) }
      else
        format.html { render :new, status: :unprocessable_entity }
      end
    end
  end
  ```
* `turbo_stream.append/prepend/replace/update/before/after(target, content = nil, partial:, locals:, html:)`,
  `remove` and `refresh`; a record as target means its `dom_id`, a record as
  content renders its partial.
* Models broadcast with `include Rusp::Broadcasts` and `broadcast_append_to`,
  `broadcast_remove_to` and the others in their callbacks; from anywhere,
  `Rusp::Turbo.broadcast_update_to("room", @room, target: "count", html: "3")`.
  `turbo_stream_from "messages"` subscribes a page (the routes need
  `cable "/cable"`); stream names are signed with `SECRET_KEY_BASE`, and
  broadcasts reach every worker process.
* `turbo_frame_tag "edit", src: "/x", loading: "lazy"` (or with a block) renders `<turbo-frame>`.

Pages that keep working offline -- the manifest and service worker of
`app/views/pwa`, an outbox for writes, sync on reconnect -- are
[offline.md](offline.md) (`rusp generate pwa`).

## Live views (Rusp::Live)

Server-rendered views that update over the cable WebSocket, in the spirit
of Phoenix LiveView: state lives on the server in plain instance
variables, the browser sends events, and the server answers with only the
parts of the page that changed.

```ruby
# app/live/counter_live.rb
class CounterLive < Rusp::Live
  every 1000, :tick                  # the client sends `tick` every second

  def mount(params)                  # Rusp::Params (String values)
    @count = params[:start].to_i
    subscribe("counter")             # receive Rusp::Live.broadcast("counter", ...)
  end

  def inc(params)                    # public methods are events: rusp-click="inc"
    @count += (params[:by] || 1).to_i
  end

  def tick; @ticks = @ticks.to_i + 1; end

  def handle_event(name, params)     # any other event name
    @count = 0 if name == "reset"
    push_event("reset", { "count" => 0 })   # CustomEvent "rusp:reset" on the root
  end

  def handle_info(message)           # from Rusp::Live.broadcast
    @count += message[:by].to_i
  end
end
```

```erb
<%# app/live/counter_live.html.erb (or app/views/live/counter_live.html.erb) %>
<button rusp-click="inc" rusp-value-by="10">+10</button> <output><%= @count %></output>

<%# any page; the layout needs rusp_javascript_tag, the routes `cable "/cable"` %>
<%= live_render CounterLive, id: "counter", params: { start: 10 } %>
```

A live view can also be a page of its own:

```ruby
# config/routes.rb
Rusp.routes do
  live "/products", ProductsLive          # path and query params reach mount and handle_params
  live "/products/:id", ProductLive
  cable "/cable"
end
```

The page is the application layout around the view (the root element
carries `rusp-main`). Links between live pages (`live_redirect`,
`push_navigate`) mount the next view over the same WebSocket: no page
load, no new socket, and the statics the browser already holds stay valid.

### How an update travels

`rusp build` compiles each live template twice: to plain HTML (the first
render, inside the page) and into its *static parts* and *dynamic slots*.

```erb
<p>Count: <%= @count %></p>
<% if @admin %><a href="/edit">edit</a><% end %>
<ul><% @rows.each do |r| %><li id="r<%= r.id %>"><%= r.name %></li><% end %></ul>
```

* Text between tags is static. Each static part, each branch of an
  `if`/`unless`/`case` and each loop body gets a number at build time;
  its text travels once per socket.
* `<%= %>` is a slot. The server keeps a 64-bit hash of each slot's last
  output (no rendered HTML) and sends a slot only when its output changed:
  `@count += 1` sends `{"0":"11"}`.
* A branch is a slot holding a tree of its own: switching branches sends
  the new branch's slots (and its statics the first time); inside a branch
  only changed slots go.
* A loop (`each`, `each_with_index`, `times`, ... any `do |x|` block) is a
  slot holding a list: the body's statics once, a list of slots per item.
  An update sends only the items that changed (`{"k":{"7":{"1":"new"}}}`),
  items found one place up or down (an insert or delete shifts the rest:
  `{"k":{"8":7}}`), new items in full and the new length (`{"n":999}`).
* Block helpers (`form_with ... do`, `content_tag ... do`) are one slot
  each; inside a loop body, branches and inner loops are one slot each.
* Outside loop bodies, a slot, branch or loop whose instance variables
  the event did not change is not even evaluated (change tracking, below).

A loop renders every item on every render of its view: the server keeps
no copy of the collection, so a change made in place (`@rows[3].n += 1`)
is found by hashing each item's output. That is fast for hundreds of
items; for long lists use a stream (below), whose render sends only the
items given to `stream_insert` and keeps nothing.

The browser keeps a copy of the template (statics and slots), merges each
diff into it, renders it back to HTML and morphs the DOM: unchanged nodes
stay, a focused input keeps its value and caret.

Every client message gets exactly one reply (possibly `{}`), which is how
the browser knows when to drop loading classes.

### Change tracking

As in Phoenix LiveView, a render after an event evaluates only the parts
of the template that depend on what the event changed; the rest is not
run at all, so it costs nothing and sends nothing. `rusp build` works it
out from the source, with no API to call:

* **What each part reads.** Every slot, branch (`if`/`unless`/`case`) and
  loop outside loop bodies gets the instance variables it reads: directly
  (`<%= @user.name %>`), through locals the template set
  (`<% total = @cart.total %>`), through the view's own methods and
  `attr_reader`s it calls (`<%= price_label %>`), and through block
  helpers (`form_with model: @product do |f|`). Each such variable gets a
  bit.
* **What each handler may change.** Each event's method, `handle_event`,
  `handle_info`, `handle_params` and a component's `update_assigns` gets
  every instance variable it mentions, through the view's methods it
  calls. A read counts too, since it can lead to a change in place
  (`row = @rows[i]; row.n += 1` changes `@rows`), and variables that may
  hold the same objects count together (after `@selected = @rows[i]`, a
  change through `@selected` re-renders what reads `@rows`). Variables only
  ever set to numbers, true, false, nil or symbols never share an object.
  `stream`, `stream_insert` and `stream_delete` change `@streams`.
* **At run time** the dispatch marks the handler's bits dirty before it
  runs; the render evaluates a part only when it was never rendered or one
  of its bits is dirty, then clears them. An evaluated part's output is
  still hashed and sent only when it changed, so a handler that sets a
  variable to the value it had sends nothing.

```erb
<p>Count: <%= @count %></p>                      <%# reads @count %>
<% @rows.each do |row| %><tr><td><%= row.n %></td></tr><% end %>   <%# reads @rows %>
```

```ruby
def inc; @count += 1; end            # marks @count: the loop over 1,000 rows is not evaluated
def bump(params); @rows[params[:i].to_i].n += 1; end   # marks @rows: the loop runs, one row is sent
```

Inside a loop that does run, a body of `<%= %>` slots and `<% %>`
statements alone (no `if`, inner loop or block helper) keeps each row's
values from the last render when they are Integers, Strings (a copy, so a
String changed in place counts as changed) or nil: a row whose values are
the same as the row at its index last time is not rendered at all, so
`bump` above renders the one row it changed, not all 1,000. A row holding
any other value (a Float, a Symbol, an object, `raw` HTML) renders and is
compared by its hash, as before.

`bench/live_run.rb`'s dashboard view is that page: an `inc` there costs
what a counter's does (below), against 2.41 million instructions when
every slot ran. A live component tracks its own variables: an event aimed
at it, or the parent's render calling its `update_assigns`, evaluates only
the component's parts that read what changed.

A part is always evaluated, as without tracking, when its inputs cannot be
told from the source: it reads a global, a class variable, a constant other
than `Rusp::JS`, `self`, or calls a helper that is not a pure function of
its arguments (`render`, `live_component`, `uploads`, `live_file_input`,
`params`, `current_user`, `cycle`, ...). Pure helpers (`t`, `l`,
`link_to`, `number_to_currency`, `dom_id`, `*_path`, `live_patch`,
`Rusp::JS`, ...) are followed through their arguments; a part that reads no
variable at all is rendered once. A handler that passes `self` along
(`me = self; Rusp.spawn { me.send_info(...) }`), calls a method by a
computed name (`send`, `instance_variable_set`) or calls a method another
file of the app defines marks every bit. Code outside the view that
changes its variables directly is not seen: hand the change to the view
with `send_info` (its `handle_info` is tracked). `RUSP_LIVE_TRACKING=0`
at build time turns tracking off.

### Events and attributes

| Attribute | Sends / does |
|---|---|
| `rusp-click="event"` | a click: the element's `rusp-value-*` and its `value` attribute (plus `Rusp.metadata.click(e, el)`); also `rusp-click-away`, clicks outside the element |
| `rusp-submit="event"` | the form's fields and the submit button's name and value (inputs read-only, submit buttons disabled until the reply) |
| `rusp-change="event"` | on a form: all its fields plus `_target` (the field that changed) and `_unused_<name>` for fields not touched yet; on an input: its value. A reset button sends one with `_target` its name. A number field holding no number sends nothing |
| `rusp-blur`, `rusp-focus` | the field's `value` (never rate-limited) |
| `rusp-window-focus`, `rusp-window-blur` | the page gained or lost focus |
| `rusp-keydown`, `rusp-keyup` | `key` and `value` (plus `Rusp.metadata.keydown`); `rusp-key="Escape"` filters; `rusp-window-keydown` / `rusp-window-keyup` listen on the window |
| `rusp-value-<name>="..."` | an extra param |
| `rusp-target="#selector"` or `"<%= myself %>"` | the event goes to a live component (or the live view the selector is in) |
| `rusp-debounce="300"` / `"blur"` | waits for a pause (empty: 300 ms; text inputs wait 150 ms without it) or for the field to lose focus; on an input it applies to that input only |
| `rusp-throttle="300"` | at most one event per period (empty: 300 ms); on `rusp-keydown` only a key held down is throttled. A submit, or a change of another field, cancels a form's waiting events |
| `rusp-page-loading` | the element's events dispatch `rusp:page-loading-start` / `-stop` on window |
| `rusp-disable-with="Saving..."` | the button's text until the reply (empty: the button is only disabled); on a form's buttons it applies during a submit |
| `rusp-feedback-for="name"` | hidden until the user touched field `name` (errors under a field) |
| `rusp-no-unused-field` | on a form or input: no `_unused_` params |
| `rusp-auto-recover="event"` / `"ignore"` | the event a form sends after a reconnect (default: its `rusp-change`) |
| `rusp-trigger-action` | rendered on a form, the form is submitted over HTTP to its `action` (after a last validation over the socket) |
| `rusp-update="stream"`, `"append"`, `"prepend"`, `"ignore"` | how the element's children are patched (`ignore`: neither its children nor its attributes, `data-*` merged) |
| `rusp-ignore` | the element is never patched |
| `rusp-patch-focused` | a focused input is patched too (normally the user's typing wins) |
| `rusp-mounted="<%= Rusp::JS... %>"` | commands run when the element is added (or when its view first joins) |
| `rusp-remove="<%= Rusp::JS... %>"` | commands run when the element is removed; it stays until their transitions end |
| `rusp-connected`, `rusp-disconnected` | commands run on the view's elements when its socket joins or drops |
| `rusp-viewport-top="event"`, `rusp-viewport-bottom="event"` | on a container (a stream's): the event when its first child comes into view at the top, or its last at the bottom (infinite scroll) |
| `rusp-drop-target="name"` | files dropped on it go to upload `name` (`live_file_input :name`) |
| `rusp-hook="Name"` | a client hook |

While a reply is pending the element has the class `rusp-click-loading`
(`rusp-submit-loading` on a submitting form, `rusp-change-loading` on the
form and the input that changed, `rusp-keydown-loading`, ..., and on the
elements a push's `loading:` names); a root whose socket dropped has
`rusp-disconnected`. The page-loading events also fire around the first
join (`detail.kind` `"initial"`), live patches (`"patch"`) and live
navigation (`"redirect"`), for a progress bar:

```js
window.addEventListener("rusp:page-loading-start", (e) => topbar.show())
window.addEventListener("rusp:page-loading-stop", (e) => topbar.hide())
```

### Flash

A live view has a flash of its own, read as in any view:

```erb
<% if flash[:notice] %>
  <p class="notice"><%= flash[:notice] %>
    <button rusp-click="lv:clear-flash" rusp-value-key="notice">x</button></p>
<% end %>
```

```ruby
def save(params)
  @product.update(params.require(:product).permit(:name))
  put_flash :notice, "Saved"       # shown at once
end

def dismiss = clear_flash(:notice) # clear_flash alone: every message
```

`put_flash(kind, message)` shows the message in the reply to the event;
`clear_flash`, or an element with `rusp-click="lv:clear-flash"`
(`rusp-value-key="notice"`: that message; without it, all), takes it away.
The flash is tracked like an instance variable: only the parts that read
it render when it changes, and an event that leaves it alone does not
render them. The page's flash (the notice of the redirect that led there)
is the live view's first render's, and its `rusp-flash` attribute (signed)
hands it to the connected view, so it does not flicker away on the join.
A live navigation (`push_navigate`, a `rusp-navigate` link) takes the
flash to the next view; `redirect(to:)` hands it to the next page's
`flash` (through a short-lived signed cookie rusp.js sets). A live
component's `put_flash` fills the component's own flash.

### Live navigation and URL state

```ruby
def handle_params(params, uri)     # after mount on connect, and after each live patch
  @sort = params[:sort] == "price" ? "price" : "name"
end

def sort(params)
  push_patch(to: "/products?sort=#{params[:by]}")   # URL changes, handle_params runs
end

def open(params)
  push_navigate(to: "/products/#{params[:id]}")     # another live route, same socket
end
```

```erb
<%= live_patch "By price", to: "/products?sort=price" %>     <%# <a href rusp-patch> %>
<%= live_redirect "Clock", to: "/clock" %>                    <%# <a href rusp-navigate> %>
```

`push_patch`/`live_patch` keep the view mounted and call `handle_params`
with the new URL's parameters; the back and forward buttons do the same.
`push_navigate`/`live_redirect` mount the URL's live route on the same
subscription (a URL that is not a live route is loaded); `replace: true`
replaces the history entry. `redirect(to:)` loads a page.
`self.page_title = "..."` sets `document.title`.

### Streams and temporary assigns

A stream sends a collection's items without the server keeping them:

```ruby
def mount(params)
  stream :products, Product.order(:name).to_a
end

def save(params)
  product = Product.create!(name: params[:name])
  stream_insert :products, product, at: 0          # at: -1 appends (default), 0 prepends, n inserts there
end

def remove(params)
  stream_delete :products, Product.find(params[:id])   # by DOM id "products-<id>"
end
```

```erb
<ul id="products" rusp-update="stream">
  <% @streams[:products].each_item do |dom_id, product| %>
    <li id="<%= dom_id %>"><%= product.name %></li>
  <% end %>
</ul>
```

Each render sends the items inserted since the last one (with where
they go), the DOM ids deleted, and `reset: true`'s "empty the list
first"; then the stream forgets them. An insert whose DOM id is already in
the list updates that element in place. `limit:` keeps the first n
(`limit: -n` the last n) in the browser. `stream(:name, items, reset: true)`
replaces the whole list.

`temporary_assign :messages, []` (in the class body) resets `@messages`
to `[]` after each render, so a long list is sent once and not kept;
render it into a `rusp-update="append"` (or `"prepend"`) container whose
children have ids.

### Forms

```ruby
def validate(params)
  @product = Product.new(params.require(:product).permit(:name, :price))
  @product.valid?
end

def save(params)
  @product = Product.new(params.require(:product).permit(:name, :price))
  push_navigate(to: "/products/#{@product.id}") if @product.save
end
```

```erb
<form rusp-change="validate" rusp-submit="save">
  <input name="product[name]" value="<%= @product.name %>" rusp-debounce="300">
  <% @product.errors.full_messages_for(:name).each do |m| %>
    <p class="error" rusp-feedback-for="product[name]"><%= m %></p>
  <% end %>
  <button rusp-disable-with="Saving...">Save</button>
</form>
```

`rusp-feedback-for` keeps a field's errors hidden until the user has
typed in it or left it (or submitted the form); on the server,
`params.require(:product).used_input?(:name)` says the same (fields not
touched yet arrive as `_unused_<name>`, as in Phoenix). After a reconnect,
every form with `rusp-change` sends its current values once
(`rusp-auto-recover="other_event"` names another event, `"ignore"` none),
so what the user typed survives a server restart. During a submit the
form has `rusp-submit-loading`, its inputs are read-only and its submit
buttons disabled (with `rusp-disable-with`'s text); the button that
submitted it sends its name and value. To finish over HTTP (a sign-in that
sets the session), render `rusp-trigger-action` on the form once the
socket's validation passed: the browser then submits it to its `action`.

### Live components

A live component keeps its own state inside a live view and gets the
events aimed at it:

```ruby
# app/live/todo_component.rb
class TodoComponent < Rusp::LiveComponent
  def mount(params)                 # once per id
    @editing = false
  end

  def update_assigns(assigns)       # on every render of the view
    @todo = assigns[:todo]
  end

  def edit                          # rusp-click="edit" rusp-target="<%= myself %>"
    @editing = true
  end
end
```

```erb
<%# in the view's template %>
<% @todos.each do |todo| %>
  <%= live_component TodoComponent, id: "todo-#{todo.id}", todo: todo %>
<% end %>

<%# app/live/todo_component.html.erb %>
<p><%= @todo.title %> <button rusp-click="edit" rusp-target="<%= myself %>">Edit</button></p>
```

Each component renders into a diff of its own (`"c":{"3":{...}}` in a
reply; the view's slot holds only a reference to it). An event with
`rusp-target` re-renders only that component; a render of the view calls
`update_assigns` on each component it renders, and a component's output
that did not change is not sent. A component the view stops rendering is
dropped. `rusp-target` also takes a selector inside a component
(`rusp-target="#todo-5"`). Function components with slots are the
partials and class components above (`render ... do`, `slot`), and they
work in live templates too.

### Uploads

```ruby
def mount(params)
  allow_upload :photos, accept: %w[.jpg .png image/webp], max_entries: 3, max_file_size: 8_000_000
end

def save(params)
  consume_uploads(:photos) { |file, entry| @album.photos.attach(file) }   # Active Storage
end
```

```erb
<%= live_file_input :photos %>
<% uploads(:photos).entries.each do |e| %>
  <progress value="<%= e.progress %>" max="100"></progress> <%= e.name %>
<% end %>
<button rusp-click="save">Save</button>
```

The browser announces each chosen file (refused when too large, of a type
not accepted, or past `max_entries`: a `rusp:upload-error` event on the
input), then sends it over the WebSocket in 64 KiB chunks; the render after
each chunk shows the progress. `consume_uploads` hands each complete file
over as a `Rusp::UploadedFile` (what a multipart form gives a controller,
so `attach` takes it) and deletes it afterwards; `cancel_upload(:photos,
ref)` drops one. The chunks are kept in memory until consumed, so keep
`max_file_size` to what a worker can hold.

### JS commands

`Rusp::JS` builds DOM operations that run in the browser without a round
trip, optionally ending with an event to the server; every command of
Phoenix.LiveView.JS is here with the same options. Put a chain in any event
attribute (`rusp-click`, `rusp-submit`, `rusp-change`, `rusp-keydown`, ...,
`rusp-mounted`, `rusp-remove`, `rusp-connected`) or in a data attribute that
`exec` runs:

```erb
<button rusp-click="<%= Rusp::JS.toggle(to: "#menu", transition_in: ["ease-out duration-200", "opacity-0", "opacity-100"]) %>">Menu</button>
<div id="menu" rusp-click-away="<%= Rusp::JS.hide(to: "#menu").push("menu_closed") %>">...</div>

<div id="modal" data-cancel="<%= Rusp::JS.hide(to: "#modal").pop_focus %>"
     rusp-window-keydown="<%= Rusp::JS.exec("data-cancel", to: "#modal") %>" rusp-key="Escape">...</div>
<button rusp-click="<%= Rusp::JS.push_focus.show(to: "#modal").focus_first(to: "#modal") %>">Open</button>
```

**Targets.** Every command that acts on elements takes one of `to: "css"`
(matched in the document), `inner: "css"` (inside the element the command
runs on), `closest: "css"` (its nearest ancestor that matches) -- Phoenix's
`to: {:inner, ...}` and `to: {:closest, ...}` -- or none: the element itself.

**Transitions** are `[running, start, end]` class lists: the running and
start classes are added, on the next frame start gives way to end, and
after `time:` ms (200 by default) running and end are removed. One String
of classes is held for `time:`. `blocking: false` lets the server's patches
in during the transition (by default they wait for it, as in Phoenix).

| Command | Options | Does |
|---|---|---|
| `show` | target, `transition:`, `time:`, `display:` (`"block"`; table rows and cells get theirs), `blocking:` | shows hidden elements; `rusp:show-start` and `rusp:show-end` events |
| `hide` | target, `transition:`, `time:`, `blocking:` | hides visible elements; `rusp:hide-start` / `rusp:hide-end` |
| `toggle` | target, `transition_in:`, `transition_out:` (Phoenix's `in:`/`out:`; `transition:` sets both), `time:`, `display:`, `blocking:` | show or hide |
| `add_class(names)` / `remove_class(names)` / `toggle_class(names)` | target, `transition:`, `time:`, `blocking:` | names: `"a b"` or `["a", "b"]` |
| `transition(classes)` | target, `time:`, `blocking:` | runs a transition |
| `set_attribute(name, value)` | target | also `set_attribute([name, value])`; not for DOM properties such as an input's value (use `dispatch`) |
| `remove_attribute(name)` | target | |
| `toggle_attribute(name, value)` / `toggle_attribute(name, value, other)` | target | sets or removes; or switches between two values |
| `ignore_attributes(names)` | target | the server's later changes to these attributes (and their removal) are not applied; `"data-*"` is a wildcard, `"*"` every attribute |
| `focus` / `focus_first` | target | the element, or its first focusable child |
| `push_focus` / `pop_focus` | target / none | remembers the element; focuses the last one remembered |
| `dispatch(event)` | target, `detail:`, `bubbles:` (true), `blocking:` (false: true holds patches until the listener calls `event.detail.done()`) | a CustomEvent (a MouseEvent for `"click"`) |
| `push(event)` | `value:` (merged over `rusp-value-*`), `target:` (selector or component id, over `rusp-target`), `loading:` (a selector whose elements get the loading class too), `page_loading:` | an event to the server; inside `rusp-submit`/`rusp-change` it carries the form's fields |
| `exec(attr)` | target | runs the commands in that attribute of the target (or of the element) |
| `navigate(href)` / `patch(href)` | `replace:` | live navigation / live patch (a plain page load outside live views) |
| `concat(other)` | | this chain, then the other's |

Commands chain (`Rusp::JS.add_class("open").push("opened")`); `Rusp::JS.new`
is an empty chain. They are **patch-aware**: what a command set -- classes
added or removed, attributes set or removed, the visibility from
show/hide, the classes of a running transition -- stays on the element when
the server patches it later, as in Phoenix. Commands that do not need the
server work outside live views too.

From the server, `exec_js(Rusp::JS.show(to: "#saved"))` runs commands on
the root after the render (`exec_js(js, to: "#el")` on other elements); with
a data attribute this is Phoenix's `push_event` + `liveSocket.execJS`
pattern in one call. In the browser, `Rusp.execJS(el, encoded)` runs an
encoded chain and `Rusp.js()` (or a hook's `this.js()`) has the commands
as functions: `show(el, opts)`, `hide`, `toggle`, `addClass(el, names,
opts)`, `removeClass`, `toggleClass`, `transition(el, classes, opts)`,
`setAttribute(el, name, value)`, `removeAttribute`, `toggleAttribute(el,
name, v1, v2)`, `ignoreAttributes(el, names)`, `push(el, event, opts)`,
`navigate(href, opts)`, `patch(href, opts)`, `exec(encoded)`.

### Client hooks

```html
<script>
  window.RuspHooks = {
    Chart: {
      mounted() { this.chart = draw(this.el); this.handleEvent("points", (p) => this.chart.add(p)) },
      beforeUpdate(toEl) { this.scroll = this.el.scrollTop },
      updated() { this.chart.refresh() },
      destroyed() { this.chart.dispose() },
    },
    Search: {
      async mounted() { const r = await this.pushEvent("suggest", { q: "ru" }); this.show(r.items) },
    },
  }
</script>
<canvas id="chart" rusp-hook="Chart"></canvas>
```

Callbacks: `mounted`, `beforeUpdate(toEl)`, `updated`, `destroyed`,
`disconnected`, `reconnected`. In a hook: `this.el`, `this.liveSocket`
(`window.Rusp`), `this.pushEvent(event, value, cb)` (without `cb`, a
promise of the server's reply: `reply({ "items" => [...] })` in the
handler), `this.pushEventTo(selectorOrElement, event, value, cb)`,
`this.handleEvent(name, fn)` (the server's `push_event`; answers a ref for
`this.removeHandleEvent(ref)`), `this.upload(name, files)` /
`this.uploadTo(target, name, files)` (files into `live_file_input :name`)
and `this.js()`. Hooks added later go in `Rusp.hooks.Name = {...}`.

A hook can live in the template beside the markup that uses it (as
Phoenix's colocated hooks):

```erb
<canvas id="chart" rusp-hook=".Chart"></canvas>
<script type="rusp/hook" name=".Chart">
  export default {
    mounted() { this.chart = draw(this.el) },
    updated() { this.chart.refresh() },
  }
</script>
```

`rusp build` takes each `<script type="rusp/hook">` out of the template
and puts it at the front of the embedded rusp.js, so the page and every
diff carry only the markup, and the hook costs no request of its own. A
name that starts with a dot belongs to its template: `.Chart` in
`app/live/stats_live.html.erb` is registered as `StatsLive.Chart`, and the
template's `rusp-hook=".Chart"` says so; other names are global. The
script is a module body without imports: `export default` gives the hook.
In development an edited hook is served at the next reload of the page
(the first hook of an app needs a restart of `rusp server`).

The client (`window.Rusp`): `connect()`, `disconnect()`, `isConnected()`,
`execJS(el, encoded)`, `js()`, `enableDebug()` / `disableDebug()` (every
live message logged in the console, kept for the tab's session),
`enableLatencySim(ms)` / `disableLatencySim()`, `Rusp.connectParams =
{...}` (or a function of the view's root; also `window.RuspConnectParams`
before rusp.js loads): sent with each join, read in `mount` with
`connect_params[:tz]`; `Rusp.metadata = { click: (e, el) => ({ x: e.clientX }),
keydown: (e, el) => ({ meta: e.metaKey }) }`: more values for each such
event; `Rusp.dom.onBeforeElUpdated = (from, to) => {...}`: before each
element's patch. `push_event` dispatches `rusp:<name>` on the view's root;
it bubbles, so `window.addEventListener("rusp:name", (e) => e.detail)`
hears it too.

### Server pushes and presence

`Rusp::Live.broadcast(topic, hash)` reaches `handle_info` of every view
that called `subscribe(topic)`, in every worker. `handle_info` runs on
the server, in the worker that holds the view: the broadcast is parsed
once per worker, each view's `handle_info` runs at the end of the event
loop's pass, and only the resulting diff travels, pushed as
`[{"0":"11"}]` (a one-element array: it answers no client message). A
`handle_info` that changes nothing sends nothing. `every ms, :event` runs
a timer in the browser while the socket is up.

`send_info(message)` hands a message to the view's own `handle_info` the
same way, which is how work started from an event comes back to the view:

```ruby
def export(params)
  me = self
  filter = @filter
  Rusp.spawn { me.send_info({ "done" => Report.build(filter).id }) }   # on a coroutine of its own
end

def handle_info(message)
  @report_id = message[:done].to_i if message[:done]
end
```

`send_info` answers false (and the message is dropped) once the view is
gone: its socket closed, or a live navigation mounted another view.

```ruby
def mount(params)
  track_presence("room:#{params[:id]}", current_user.id, { "name" => current_user.name }) if connected?
  @people = presence_list("room:#{params[:id]}")
end

def handle_info(message)
  @people = presence_list("room:#{@room_id}") if message[:presence] == "diff"
end
```

`track_presence` puts the view in the topic's presence (Rusp::Presence,
every worker) until its socket closes; joins and leaves arrive in
`handle_info` as `{ presence: "diff" }`.

### Reconnects, errors and development

When the socket drops, the root gets `rusp-disconnected`; on reconnect each
view joins again with its signed token and current URL (mount and
`handle_params` rebuild the state), forms recover (above), and hooks get
`reconnected`. In development an exception in `mount`, an event handler,
`handle_params` or the render is shown over the page (the message and the
top of the backtrace; click to dismiss) and logged; in production it is
logged and the view keeps its last state. `Rusp.enableLatencySim(200)` in
the browser console delays every live message by 200 ms each way (kept for
the tab's session; `Rusp.disableLatencySim()`).

### Rusp's own tools

The admin panel, the job monitor, the mail inbox and the dashboard are
live views too ([modules.md: Live tools](modules.md#live-tools)).
`Rusp::ToolLive` renders a tool's pages by running them through the app in
process with the socket's cookies, so the tool's own access rules decide
every render; its diff cuts the page into blocks (`Rusp::LiveBlocks`) so
an update carries the rows that changed.

### Phoenix LiveView parity

What Phoenix LiveView 1.2's client offers (the JS commands, bindings, form
bindings and JS interop guides) and its Rusp name. *done*: Rusp had it;
*added*: added in the next release; *gap*: not in Rusp, and why.

| Phoenix | Rusp | Status |
|---|---|---|
| Change tracking of assigns | instance variables, tracked by `rusp build` (above) | added |
| `JS.show`, `hide`, `toggle` (`display:`, `in:`/`out:`, `time:`, `blocking:`) | `Rusp::JS.show`, `hide`, `toggle` (`transition_in:`/`transition_out:`) | done; options added |
| `JS.add_class`, `remove_class`, `toggle_class` with `transition:`/`time:`/`blocking:` | same names | done; transitions added |
| `JS.transition` | `transition` | done |
| `JS.set_attribute`, `remove_attribute` | same names | done |
| `JS.toggle_attribute`, `ignore_attributes`, `focus_first`, `push_focus`, `pop_focus`, `exec`, `concat` | same names | added |
| `JS.dispatch` (`detail:`, `bubbles:`, `blocking:`) | `dispatch` | done; `bubbles:`/`blocking:` added |
| `JS.push` (`value:`, `target:`, `loading:`, `page_loading:`) | `push` | done; `loading:`/`page_loading:` added |
| `JS.navigate`, `JS.patch` (`replace:`) | `navigate`, `patch` | done |
| `to: {:inner, sel}` / `{:closest, sel}` | `inner: sel` / `closest: sel` | added |
| Commands patch-aware (sticky across patches) | classes, attributes, visibility, transitions kept | added (classes and styles only before) |
| `phx-click`, `phx-click-away` (value attribute, click metadata) | `rusp-click`, `rusp-click-away` (`Rusp.metadata`) | done; value and metadata added |
| `phx-focus`, `phx-blur` | `rusp-focus`, `rusp-blur` | done |
| `phx-window-focus`, `phx-window-blur` | `rusp-window-focus`, `rusp-window-blur` | added |
| `phx-keydown`, `phx-keyup`, `phx-window-keydown`/`-keyup`, `phx-key` | `rusp-` names | done; repeat-only throttle on keydown added |
| `phx-debounce` (ms, `blur`), `phx-throttle` | `rusp-debounce`, `rusp-throttle` | done; empty value 300 ms, timers reset on submit/other field, throttle on clicks added |
| `phx-value-*`, `phx-target` | `rusp-value-*`, `rusp-target` | done; a selector in another live view added |
| `phx-mounted`, `phx-remove` | `rusp-mounted`, `rusp-remove` | added |
| `phx-connected`, `phx-disconnected` | `rusp-connected`, `rusp-disconnected` | added |
| `phx-viewport-top`, `phx-viewport-bottom` | `rusp-viewport-top`, `rusp-viewport-bottom` | added (without the `_overran` flag) |
| `phx-page-loading`, `phx:page-loading-start`/`-stop` | `rusp-page-loading`, `rusp:page-loading-start`/`-stop` | added |
| `phx-click-loading`, `phx-submit-loading`, `phx-change-loading` | `rusp-click-loading`, ... | done; on the changed input, on `loading:` targets and read-only inputs during a submit added |
| `phx-update` `replace`, `stream`, `ignore` | `rusp-update` (also `append`, `prepend`) | done; `ignore` now also keeps attributes (merging `data-*`) |
| `phx-patch-focused` | `rusp-patch-focused` | added |
| `phx:show-start`/`-end`, `phx:hide-start`/`-end` | `rusp:` names | added |
| `phx-hook` | `rusp-hook` | done |
| `phx-change` (`_target`), `phx-submit` | `rusp-change`, `rusp-submit` | done; submitter, form reset, number fields without a number added |
| `_unused_` params, `used_input?`, `phx-no-unused-field` | same, `Params#used_input?`, `rusp-no-unused-field` | added (`rusp-feedback-for` also does it in the browser) |
| `phx-auto-recover` | `rusp-auto-recover` | done |
| `phx-trigger-action` | `rusp-trigger-action` | added |
| `phx-disable-with` | `rusp-disable-with` | done; empty value (disable only) and buttons of a submitting form added |
| Uploads (`allow_upload`, `live_file_input`, progress, `consume_uploaded_entries`) | `allow_upload`, `live_file_input`, `consume_uploads` | done |
| `phx-drop-target` | `rusp-drop-target` | added |
| Hook callbacks `mounted`, `updated`, `destroyed`, `disconnected`, `reconnected` | same | done |
| `beforeUpdate` | same | added |
| `pushEvent` with a reply (callback or promise), `{:reply, map, socket}` | `pushEvent`, `reply(map)` | reply and promise added |
| `pushEventTo`, `handleEvent`, `removeHandleEvent`, `upload`, `uploadTo`, `this.js()`, `this.liveSocket` | same | pushEventTo/handleEvent done; the rest added |
| `push_event` (heard on window) | `push_event` (`rusp:name`, bubbles to window) | done |
| JS from the server (`push_event` + `liveSocket.execJS`) | `exec_js(js, to:)`, `Rusp.execJS` | added |
| `liveSocket.enableDebug`, `enableLatencySim`, `connect`, `disconnect`, `isConnected`, `js()` | `Rusp.` same | latency done; the rest added |
| LiveSocket `params` (`get_connect_params`), `metadata`, `dom.onBeforeElUpdated` | `Rusp.connectParams` (`connect_params`), `Rusp.metadata`, `Rusp.dom.onBeforeElUpdated` | added |
| `put_flash`, `clear_flash`, `lv:clear-flash`, the flash across `push_navigate` and `redirect` | same names (Flash, above) | added; the flash is change-tracked |
| `phx-track-static` | -- | gap: a deploy restarts the server and the client joins again; stale assets are not detected in open tabs |
| Colocated hooks (`ColocatedHook`) | `<script type="rusp/hook" name=".Name">` in the template (Client hooks, above) | added; embedded in rusp.js, no bundler |
| `bindingPrefix` | -- | gap: the prefix is `rusp-` |
| Uploaders (direct to cloud storage) | -- | gap: live uploads go over the socket (`direct_upload` exists for plain forms) |
| `enableProfiling` | -- | gap: `enableDebug` logs each message; no timing profile |

### The wire

Live views ride the cable WebSocket (actioncable-v1-json). The browser
subscribes with a short identifier (`{"channel":"Live","n":1}`) and then
sends its live messages in a short form, `[n, data]`, which the server
routes to that subscription: the join `[1,{"action":"j","t":token,"u":url}]`,
then events such as `[1,{"action":"e","e":"inc"}]` (28 bytes for a click).
The cable's own `message` command works too, and so does a client of the
first protocol (the token in the identifier). A join with `"s":1` (rusp.js
sends it) gets its replies in the short form too, `[n, diff]`: a counter's
update is `[1,{"0":"11"}]`, 14 bytes (67 inside the cable envelope, which
a join without `s` still gets). A diff that `handle_info` caused answers
no message and comes as a one-element array, `[1,[{"0":"11"}]]`.

A reconnect (the socket dropped, a server restarted) keeps the statics
the browser holds: rusp.js joins again with their numbers (`"h":"3,7"`),
and when the page's token names the same build (a hash of the build's
statics) the server does not send them again, so the rejoin carries only
the view's values. After a deploy the token names the old build and every
static comes again.

`bench/live_run.rb` compares Rusp with Phoenix LiveView on the same views
(a counter; 1,000 table rows of which each event changes one, as a loop
and as a stream; a form validated on each change), and has two views of
its own: the dashboard, a counter beside the 1,000 rows whose event changes
only the counter, and noop, an event that changes nothing (Rusp's rows
measured 2026-12-29 on a loaded machine, change tracking on):

| view | server | update bytes | event bytes | mount bytes | instructions/event | p50 µs |
|---|---|---:|---:|---:|---:|---:|
| counter | Rusp | 67 | 28 | 240 | 84k | 80 |
| counter | Phoenix LiveView | 93 | 85 | 300 | 378k | 202 |
| rows (loop) | Rusp | 85 | 44 | 27,884 | 2.48M | 471 |
| rows (loop) | Phoenix LiveView | 121 | 94 | 49,846 | 6.32M | 2,420 |
| rows (stream) | Rusp | 123 | 44 | 35,919 | 97k | 100 |
| rows (stream) | Phoenix LiveView | 204 | 94 | 88,769 | 430k | 321 |
| form | Rusp | 89 | 82 | 360 | 194k | 119 |
| form | Phoenix LiveView | 318 | 166 | 479 | 613k | 497 |
| dashboard (a counter beside the rows) | Rusp | 67 | 28 | 27,994 | 79k (2.41M without change tracking) | 88 |
| noop (an event that changes nothing) | Rusp | 60 | 29 | 240 | 74k | 90 |

A `Rusp::Live.broadcast` to 100 subscribed views costs each view 70 bytes
down, none up and 36k server instructions (150 bytes down, 36 up and 112k
instructions when the browser handed the message back to the server).

Server memory per connected counter, from the server before its first
connection to 10,000 connected views (every worker the connections woke
included), as phys_footprint (what the processes hold privately,
compressed pages included): Rusp 3,344 bytes, Phoenix LiveView 31,038
bytes; as the growth from 5,000 to 10,000 views, 1,989 and 16,568 bytes.
RSS says less for both (1,833 and 5,335 bytes cold) because it leaves out
what the system compressed, most of an idle BEAM's memory on a loaded
machine. A view holds its assigns, a hash per slot of its last render and
the set of statics its client has; the statics themselves are constants of
the program, and the socket's upgrade request is rebuilt only when the view
asks for it.

A loop re-renders all its items to find the ones that changed (one hash
per item; an unchanged item costs no more); a stream renders only what
was inserted, so an event that changes one row of a stream costs about
what a counter's does. The noop row is the floor of an event: 74k
instructions with no render at all, 59% of its CPU time in the kernel's
socket work (the read, the write and the event loop's wakeup); a
counter's render adds about 4k.

## Mail

Mailers inherit from `Rusp::Mailer`; templates (HTML and text), mailer
layouts, attachments, `default` and `deliver_now`/`deliver_later` work as in
Rails. Mail views see every helper; `*_url` helpers use
`Rusp::Mailer.default_url_host = "example.com"` (or `RUSP_MAIL_HOST` /
`RUSP_HOST`). Attachments make the message multipart/mixed; non-ASCII
subjects are RFC 2047-encoded. `mail(body:)` / `mail(html:)` still work
without templates; `UserMailer.new.welcome(u)` needs `template: "welcome"`
for templates (the class-level `UserMailer.welcome` the build generates
tells `mail` its action name).

Previews: in development (`RUSP_ENV=development`) or with
`RUSP_MAIL_PREVIEWS=1`, `/rusp/mailers` lists every method of
`app/mailers/previews/*_preview.rb` and shows each message's headers, HTML
(`?part=html`), text (`?part=text`) and source (`?part=raw`).

```ruby
class UserMailerPreview < Rusp::MailerPreview
  def welcome
    UserMailer.welcome(User.new(name: "Ada", email: "ada@example.com"))
  end
end
```

### Delivery: SMTP or a provider's HTTP API

`RUSP_MAIL_DELIVERY` picks how messages leave: `log` (the default;
printed), `file` (`tmp/mails/*.eml`), `test` (`Rusp::DELIVERIES`), `smtp`
(`SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_TLS`:
STARTTLS or SMTPS through Rusp's TLS client), or one of five HTTP APIs:
Amazon SES, Postmark, Resend, SendGrid or Mailgun. Those five are
integrations (`lib/rusp/integrations/mail_ses`, `mail_postmark`,
`mail_resend`, `mail_sendgrid`, `mail_mailgun`; see
[integrations.md](integrations.md)). Each registers a
`Rusp::DeliveryMethod` with `Rusp.register_delivery_method`, and
`Rusp.mail_delivery` passes its options through (`Rusp::MAIL_SETTINGS`).

```ruby
# config/application.rb: compiles the provider in and makes it the default
# (RUSP_MAIL_DELIVERY still overrides it at run time)
Rusp.mail_delivery :postmark, api_token: ENV["POSTMARK_API_TOKEN"].to_s
Rusp.mail_delivery :resend                                  # RESEND_API_KEY
Rusp.mail_delivery :sendgrid                                # SENDGRID_API_KEY
Rusp.mail_delivery :mailgun, domain: "mg.example.com"       # MAILGUN_API_KEY
Rusp.mail_delivery :ses, region: "eu-west-1"                # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY
Rusp.mail_delivery :postmark, env: "production"             # only when RUSP_ENV is production
```

| Provider | Request | Credentials (option, else environment) | Base URL (`base_url:`, else) |
|---|---|---|---|
| `:ses` | Amazon SES v2 `POST /v2/email/outbound-emails`, the raw RFC 822 message, AWS Signature Version 4 (service `ses`) | `access_key_id:`/`secret_access_key:`/`session_token:`, else `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`; `region:` else `SES_REGION`/`AWS_REGION`/`AWS_DEFAULT_REGION`; `configuration_set:` | `SES_ENDPOINT` (`https://email.<region>.amazonaws.com`) |
| `:postmark` | `POST /email` (JSON fields, attachments) | `api_token:` else `POSTMARK_API_TOKEN` (`X-Postmark-Server-Token`); `message_stream:` (default `outbound`) | `POSTMARK_API_BASE` |
| `:resend` | `POST /emails` | `api_key:` else `RESEND_API_KEY` (Bearer) | `RESEND_API_BASE` |
| `:sendgrid` | `POST /v3/mail/send` (personalizations; text part first) | `api_key:` else `SENDGRID_API_KEY` (Bearer) | `SENDGRID_API_BASE` (`https://api.eu.sendgrid.com` for EU subusers) |
| `:mailgun` | `POST /v3/<domain>/messages.mime`, the raw message as a multipart upload | `api_key:` else `MAILGUN_API_KEY` (Basic `api:key`); `domain:` else `MAILGUN_DOMAIN` | `MAILGUN_API_BASE` (`https://api.eu.mailgun.net` for EU domains) |

Every recipient is delivered, Bcc included (SES and Mailgun get the raw
message, which carries no Bcc header, plus the full recipient list), with
both parts and the attachments as the mailer built them. A delivery is one
blocking HTTPS request through Rusp's own HTTP and TLS clients (30 s
timeout): `deliver_later` runs it in the job runner (`MailDeliveryJob`,
retried with backoff 8 times), while `deliver_now` in a controller holds
up that worker until the provider answers. A non-2xx answer raises
`Rusp::Error` naming the provider, the HTTP status and the start of its
error body (never the key). Only the providers config/application.rb names are
compiled in (an app without `Rusp.mail_delivery` carries none of it);
`test/integrations_feature_test.rb` runs all five against a fake API that
recomputes the SigV4 signature and decodes each request.

### Inbound email (mailboxes)

```ruby
# config/application.rb
Rusp.mailbox_routing(/\Asupport@/i, to: :support)      # SupportMailbox
Rusp.mailbox_routing("billing@example.com", to: :billing)
Rusp.mailbox_routing(:all, to: :catch_all)

# app/mailboxes/support_mailbox.rb
class SupportMailbox < Rusp::Mailbox
  def process
    bounce_with "empty" if mail.text_body.strip.empty?
    Ticket.create!(subject: mail.subject, from: mail.from.first, body: mail.text_body)
    mail.attachments.each { |a| ... }          # a.filename, a.content_type, a.body
  end
end
```

Mail arrives through the relay ingress: your MTA
(Postfix's pipe, Exim, a provider's forwarding) POSTs the raw message
(`Content-Type: message/rfc822`) to `/rusp/mailbox/relay` with HTTP
Basic `actionmailbox` / `RUSP_MAILBOX_PASSWORD`. The message is stored
in `rusp_inbound_emails` (with its Message-ID and a status) and routed
in the job runner (queue `mailboxes`): the first route matching a To, Cc,
Delivered-To or X-Original-To address wins. Statuses: `pending`,
`processing`, `delivered`, `bounced` (no route, or `bounce_with`),
`failed` (the mailbox raised; the job is retried). `mail` is a
`Rusp::InboundMail`: `subject`, `from`/`to`/`cc`/`recipients`,
`message_id`, `text_body`, `html_body`, `attachments`, `mail["header"]`.
The parser handles folded headers, nested multipart, base64 and
quoted-printable, RFC 2047 encoded words and RFC 2231 filenames, UTF-8 and
ISO-8859-1. `Rusp::InboundEmail.receive(raw)` feeds one from code.

Provider webhooks are the other ingresses (`Rusp.mailbox_ingress` in
config/application.rb compiles each one named and mounts its route; the relay is
always there):

```ruby
Rusp.mailbox_ingress :mailgun    # POST /rusp/mailbox/mailgun/inbound_emails/mime
Rusp.mailbox_ingress :postmark   # POST /rusp/mailbox/postmark/inbound_emails
Rusp.mailbox_ingress :sendgrid   # POST /rusp/mailbox/sendgrid/inbound_emails
```

* **Mailgun** (a route that forwards the MIME message, "store and notify"
  with `body-mime`): the request's `signature` must be the hex
  HMAC-SHA256 of `timestamp` + `token` under `MAILGUN_INGRESS_SIGNING_KEY`
  (Mailgun's HTTP webhook signing key; `MAILGUN_SIGNING_KEY` also works),
  compared in constant time, with a timestamp within 2 minutes;
  otherwise 401. A token is accepted once: the same token again
  answers 204 without storing anything (replays add nothing, Mailgun's
  retries stay idempotent); seen tokens are kept 10 minutes in
  `rusp_mailbox_tokens`, shared by every worker and server.
* **Postmark** (turn on "Include raw email content in JSON payload"): the
  message is the JSON's `RawEmail` (422 without it). Postmark does not
  sign inbound webhooks, so the webhook URL carries HTTP Basic
  credentials, `https://actionmailbox:PASSWORD@host/...`, checked in
  constant time against `RUSP_MAILBOX_PASSWORD`.
* **SendGrid** Inbound Parse (check "POST the raw, full MIME message"): the
  message is the multipart `email` field; HTTP Basic as for Postmark. With
  `SENDGRID_INBOUND_PUBLIC_KEY` (the base64 P-256 key SendGrid shows for
  signed webhooks) every request must also carry a valid
  `X-Twilio-Email-Event-Webhook-Signature` (ECDSA P-256 / SHA-256 over
  `X-Twilio-Email-Event-Webhook-Timestamp` + the raw body) with a
  timestamp within `SENDGRID_INBOUND_TOLERANCE` seconds (default 600).
  This is SendGrid's signed Event Webhook scheme: set the key only if your
  account signs Inbound Parse requests.

The SendGrid signature parser (DER signatures and keys from request
headers) is fuzzed under ASan+UBSan with the other parsers
(`test/fuzz/parsers.rb webhook --asan`); the form and multipart bodies go
through Rusp's request parsers, fuzzed already.

## Assets

Every file in `public/` is embedded in the binary under its name and under
a fingerprinted name (`/app.css` and `/app-1f2e3d4c5b6a7980.css`, 16 hex
digits of SHA-256). The tag helpers emit the fingerprinted URL, served
with `Cache-Control: public, max-age=31536000, immutable`; the plain name
keeps working with a one-hour cache. HTML files, `robots.txt` and
`favicon.ico` are not fingerprinted. `rusp.js` (and the vendored Turbo)
are embedded only when the app uses them.

### Tailwind CSS

An app laid out as tailwindcss-rails lays it out keeps that layout: the
stylesheet's source is `app/assets/tailwind/application.css` (Tailwind 4)
or `app/assets/stylesheets/application.tailwind.css` with
`config/tailwind.config.js` (Tailwind 3), and the layout links the built
file with `stylesheet_link_tag "tailwind"`. `rusp build` runs the Tailwind
CLI into `app/assets/builds/tailwind.css` when the source or a file it
scans for class names (views, helpers, `app/javascript`, components)
changed, and embeds the result with the other assets; `rusp server` runs
the CLI's watcher beside the app, so a class added to a view is in the
stylesheet the page reloads. The CLI is `TAILWINDCSS_INSTALL_DIR/tailwindcss`,
the app's `node_modules/.bin/tailwindcss`, the executable of an installed
`tailwindcss-ruby` gem of the same major version (`gem install
tailwindcss-ruby`), or `tailwindcss` on the PATH. Without one, a
`tailwind.css` built before is served as it is.

### JavaScript: import maps

JavaScript with no Node and no bundler: the
browser loads ES modules, and an import map tells it where each bare name
lives.

```ruby
# config/importmap.rb
pin "application"                                    # app/javascript/application.js
pin "@hotwired/turbo-rails", to: "turbo.min.js"      # vendor/javascript/, or Rusp's own Turbo 8
pin "chart", to: "https://cdn.jsdelivr.net/npm/chart.js@4/+esm", preload: false
pin_all_from "app/javascript/controllers", under: "controllers"
```

```erb
<%# app/views/layouts/application.html.erb, in <head> %>
<%= javascript_importmap_tags %>          <%# or javascript_importmap_tags "admin" %>
```

```js
// app/javascript/application.js
import "@hotwired/turbo-rails"                // Turbo Drive, Frames, Streams
import { greet } from "controllers/hello"   // app/javascript/controllers/hello.js
```

`rusp build` reads config/importmap.rb, embeds every file under
`app/javascript/` and `vendor/javascript/` at `/assets/<path>` (and its
fingerprinted name), and writes the map with the fingerprinted URLs, so a
deploy invalidates exactly the modules that changed. The helper writes
`<script type="importmap">`, a `<link rel="modulepreload">` for each pin
(not for `preload: false`), and `<script type="module">import
"application"</script>`; with a nonce-based Content-Security-Policy all
three carry the response's nonce. `pin_all_from` names modules by their
path under the directory (`controllers/hello`; an `index.js` takes the
directory's name). A pin that names a file Rusp cannot find stops the
build. Pins to URLs go into the map as they are; vendoring a package is
copying its ES module build into `vendor/javascript/`.

Import maps bundle nothing: no TypeScript, no JSX, no single-file
components. For those, use a Vite frontend (next section).

## JavaScript frameworks

React, Vue, Svelte, Solid and the rest work with Rusp in three ways. In
none of them does production carry Node, `node_modules` or a `dist/`
folder: the server gets one binary.

| | Import maps | Vite build | Inertia (on a Vite build) |
|---|---|---|---|
| What it is | ES modules served as they are, the default | a frontend built once by `rusp build` and embedded | React/Vue/Svelte pages rendered by Rusp controllers |
| JSX, TypeScript, `.vue`, `.svelte` | no | yes | yes |
| Node or Bun needed | never | on the build machine only | on the build machine only |
| Routing | the server | the client (`spa "/app"`) or the server | the server (`config/routes.rb`) |
| Data | HTML (and Turbo) | a JSON API (`render json:`) | props from the controller, no API to write |
| Sessions, auth, CSRF, validation | Rusp | Rusp, through the API | Rusp, as for HTML pages |
| Good for | sprinkles of JavaScript, Turbo | an existing SPA, a separate frontend team | a server-side team that wants React or Vue pages |

### A Vite frontend

```
frontend/                       (or app/frontend/, or the app root)
  package.json                  react, @inertiajs/react, vite, @vitejs/plugin-react, ...
  package-lock.json             (or bun.lock, pnpm-lock.yaml, yarn.lock)
  vite.config.js                your config: plugins, rollupOptions.input
  index.html                    a single-page app's entry (optional)
  src/inertia.jsx               an entry a layout loads with vite_javascript_tag
```

`rusp build` finds the first of `frontend/`, `app/frontend/` and the
app root that has a `package.json` with a Vite config (or a `"build"`
script), and then:

1. runs `vite build` once with the JavaScript runtime of the build
   machine: the one the lockfile names (`bun.lock` -> Bun; otherwise Node,
   for npm, pnpm and yarn projects; `RUSP_JS_RUNTIME=bun|node` decides).
   It runs your own `vite.config` with three settings added: `base:
   "/vite/"` (unless your config sets another base), `build.manifest`, and
   an output directory under `build/frontend/`. The sources' timestamps are
   remembered: an unchanged frontend is not built again;
2. embeds every output file under `/vite/` (files over 512 bytes through
   `.incbin`, as `public/` files are), with a gzip copy (`gzip -9`) of each
   text file over 1 KB, served to clients that accept gzip (`Vary:
   Accept-Encoding`, an ETag per encoding). Files under `/vite/assets/`
   (Vite's hashed names) are served `Cache-Control: public,
   max-age=31536000, immutable`; `index.html` with `no-cache`;
3. turns Vite's manifest into tables (`tmp/rusp/vite.rb`) for the helpers
   below, and its digest into Inertia's asset version.

**vite-plugin-ruby's layout.** An app with `config/vite.json` beside a
root `package.json` (the layout of the old stack's Vite gem, whose
`vite-plugin-ruby` reads that file) builds as it is: the plugin still
picks the entries (`sourceCodeDir`/`entrypointsDir`), while Rusp's base
(`/vite/`), output directory and manifest are applied after every
plugin's own settings, so its `publicOutputDir` is not used. The
manifest keys are relative to `sourceCodeDir`
(`vite_javascript_tag "application.jsx"` finds
`entrypoints/application.jsx`), and `rusp server` starts Vite's dev
server on the development `port` of config/vite.json.

Rusp never installs packages. Without `node_modules` the build stops
with the command to run (`(cd frontend && npm ci)`); the binary it then
builds needs none of them.

In a layout:

```erb
<head>
  <%= vite_client_tag %>                 <%# development only: Vite's HMR client %>
  <%= vite_react_refresh_tag %>          <%# development only: @vitejs/plugin-react's preamble %>
  <%= vite_javascript_tag "inertia" %>   <%# src/inertia.jsx %>
  <%= vite_stylesheet_tag "styles.css" %><%# a CSS entry of its own %>
</head>
```

| Helper | Production | Development (`rusp server`) |
|---|---|---|
| `vite_javascript_tag "name", ...` (also `vite_typescript_tag`) | `<script type="module">` for the hashed file, `<link rel="modulepreload">` for every chunk it imports, `<link rel="stylesheet">` for every CSS file of the entry and those chunks (`skip_preload_tags:`, `skip_style_tags:`) | `<script type="module">` for the source on the dev server |
| `vite_stylesheet_tag "name"` | the hashed CSS file | the source on the dev server |
| `vite_client_tag`, `vite_react_refresh_tag` | nothing | Vite's client, plugin-react's preamble |
| `vite_asset_path "images/logo.svg"`, `vite_image_tag` | the hashed URL | the dev server's URL |

An entry is named by its path under the frontend's root
(`"src/inertia.jsx"`), without the extension, or without `src/` or
`entrypoints/` (`"inertia"`). With a nonce-based Content-Security-Policy
every tag carries the response's nonce; `config.asset_host` prefixes the
URLs. An entry the build does not have renders as an HTML comment saying
so.

Frontends without Vite: a `package.json` whose `"build"` script writes
`dist/` (or `build/`, or the directory in `"rusp": { "outDir": "..." }`)
is built with its package manager (`npm run build`, `bun run build`, ...)
and embedded at `/` the same way (gzip copies, `index.html` not cached);
there is no manifest, so the helpers do not apply.

### Single-page apps: `spa "/app"`

```ruby
Rusp.routes do
  namespace :api do
    resources :todos
  end
  spa "/app"          # or Rusp.spa "/app" in config/application.rb; spa "/" for every path
end
```

A `GET` (or `HEAD`) under `/app` that no route and no embedded file
answers, from a client that accepts HTML, gets the frontend's
`index.html` (else `public/index.html`; `spa "/admin", index:
"admin.html"` names another file), so a reload of `/app/settings/42`
works and the client's router takes over. Routes and assets always win;
`/app/missing.js` (a file name) and JSON requests stay 404. The older
`spa_fallback "index.html"` (every unknown GET) still works.

### Inertia

[Inertia](https://inertiajs.com) lets a controller pick a page component
and its props; the official client adapters (`@inertiajs/react`,
`@inertiajs/vue3`, `@inertiajs/svelte`) render it. Routing, sessions,
authentication, authorization, validation and redirects stay in Rusp;
there is no API to write. The protocol is the API of the inertia_rails
gem, provided by Rusp (gems/inertia_rails, loaded only when the Gemfile
names it; nothing of the gem itself is compiled):

```ruby
# Gemfile
gem "inertia_rails"
```

```ruby
class ApplicationController < Rusp::Controller
  protect_from_forgery
  inertia_share appName: "Shop"                 # props every page gets
  inertia_share do                              # computed per request, in the controller
    { auth: { user: current_user&.name } }
  end
end

class ProductsController < ApplicationController
  def index
    render inertia: "Products/Index", props: {
      products: Product.order(:name).map { |p| { id: p.id, name: p.name } },
      stats: -> { Stats.compute },               # evaluated only when sent
      report: inertia_optional { Report.slow },  # only when a partial reload asks for it
      filters: inertia_always(params[:q])        # even on partial reloads that do not name it
    }
  end

  def create
    product = Product.new(product_params)
    if product.save
      redirect_to "/products", notice: "Created"
    else
      inertia_errors(product.errors)              # or a Hash: { name: "is taken" }
      redirect_to "/products/new"
    end
  end
end
```

```jsx
// frontend/src/inertia.jsx
import { createInertiaApp } from "@inertiajs/react"
import { createRoot } from "react-dom/client"
const pages = import.meta.glob("./pages/**/*.jsx", { eager: true })
createInertiaApp({
  resolve: (name) => pages[`./pages/${name}.jsx`],
  setup: ({ el, App, props }) => createRoot(el).render(<App {...props} />),
})
```

What Rusp implements of [the protocol](https://inertiajs.com/the-protocol):

* **First visit:** the layout (`application`, or `Rusp.inertia layout:
  "inertia"`, or `render inertia: ..., layout: "x"`) around `<script
  data-page="app" type="application/json">` (what the 3.x adapters read)
  and `<div id="app" data-page="...">` (what 1.x and 2.x read). `Rusp.inertia
  initial_page: :script` (or `:attribute`) writes only one; `root: "app"`
  renames the element.
* **Client visits** (`X-Inertia: true`): the page object as JSON
  (`component`, `props`, `url`, `version`, `flash`, `encryptHistory`,
  `clearHistory`), with `X-Inertia: true` and `Vary: X-Inertia`.
* **Asset version:** the digest of the build's manifest (`Rusp.inertia
  version: "..."` or `RUSP_INERTIA_VERSION` to choose one; `"dev"` under
  `rusp server`). A `GET` client visit with another `X-Inertia-Version`
  gets **409** with `X-Inertia-Location`, before routing, and the client
  reloads the page with the new assets.
* **Partial reloads:** `X-Inertia-Partial-Component` (the same component)
  with `X-Inertia-Partial-Data` (only these props) or
  `X-Inertia-Partial-Except`; lambdas are called only for props that are
  sent; `inertia_optional { }` (also `inertia_lazy`) only when asked for;
  `inertia_always(v)` always; `errors` always.
* **Shared props:** `inertia_share key: value` in a controller class
  (inherited, a subclass adds to them) and one `inertia_share do ... end`
  block per controller class (a subclass's block replaces its parent's).
  Page props win over shared props of the same name.
* **Validation errors:** `redirect_to path, inertia: { errors: record.errors }`
  (each attribute's messages, as an Array; a Hash as it is) or
  `inertia_errors(hash_or_record_errors)` (one message per attribute)
  keeps them in the session for the next Inertia page, as `props.errors`,
  under `X-Inertia-Error-Bag`'s name when the client sends one.
* **History:** `redirect_to path, inertia: { clear_history: true }` makes
  the next page clear the client's history; `encryptHistory` comes from
  `Rusp.inertia encrypt_history: true` (or `InertiaRails.configure`) or
  `render inertia: ..., encrypt_history: true`.
* **The InertiaRails namespace:** `InertiaRails.configure { |config| ... }`
  (version, encrypt_history, root_dom_id,
  use_script_element_for_initial_page), `InertiaRails.configuration.version`
  (what an app's tests send as `X-Inertia-Version`), `InertiaRails.optional`,
  `.lazy` and `.always`.
* **Redirects:** `redirect_to` answering a `PUT`, `PATCH` or `DELETE`
  client visit is a **303** (so the client follows it with a `GET`);
  `inertia_location(url)` is a 409 with `X-Inertia-Location` for a client
  visit (an external site, or a non-Inertia page) and a plain redirect
  otherwise.
* **Flash:** `flash[:notice]` and the rest go out as the page's `flash`
  (Inertia 3's `page.flash`; read `usePage().flash`).
* **CSRF:** the session's token is also set as the `XSRF-TOKEN` cookie
  (not HttpOnly), which the adapters send back as `X-XSRF-TOKEN`;
  `protect_from_forgery` accepts that header beside `X-CSRF-Token`.

`render inertia:` is compiled to `render_inertia` (which you may call
directly), an `inertia_share do` block to a method, and redirect_to's
one-line `inertia: { errors: x }` / `inertia: { clear_history: x }` to
typed keywords, by `rusp build` (the `rewrite` lines of
gems/inertia_rails/integration.rusp); props go out through Rusp's JSON
encoder (records through their `to_json`). Not implemented: server-side
rendering (it would need Node beside the binary), deferred and merge props.

### Development: `rusp server`

`rusp server` starts the frontend's dev server beside the app: Vite with
your config plus Rusp's (port 5173, or config/vite.json's development
`port`, or `RUSP_VITE_PORT`; `base`;
`server.origin`, so CSS `url()`s and imports resolve to it; CORS for the
app's origin), in a process group of its own, restarted if it exits, and
sets `RUSP_VITE_DEV_SERVER=http://localhost:5173` for the app. The
helpers then point at the dev server: `vite_client_tag` loads Vite's HMR
client, edits to components hot-reload in place (with
`@vitejs/plugin-react` and `vite_react_refresh_tag`, keeping React state),
and a single-page app's `index.html` is served with its script tags
pointing at the dev server. Ruby edits reload the app as before. Ctrl-C
(or `kill -INT`/`-TERM` of `rusp server`) stops the app and the dev
server's whole process group (Vite and its esbuild workers), then exits.
A frontend without a Vite config gets its `"dev"` script run the same
way. `RUSP_VITE=0` starts no dev server: development builds then run `vite
build` and embed its output, as a release build does.

The example app `examples/spa` has all of it: Inertia pages (login with
validation errors, a dashboard with lazy and optional props, deletes),
a JSON API, a single-page app under `/app` with client-side routes, and
`test/frontend_feature_test.rb` drives its binary from an empty directory,
and `rusp server`'s dev loop.

```sh
(cd examples/spa/frontend && npm ci)   # once, on the build machine
cd examples/spa
rusp server                           # http://localhost:3000, Vite on :5173
rusp build                            # bin/spa: the whole app, frontend included
scp bin/spa server:                    # nothing else to copy
```

## Under Spinel

* Templates are methods (`__v_posts_index`, `__p_posts_post(__o, post, locals)`,
  `__l_application`); `tmp/rusp/views.rb` also defines `rusp_view`,
  `rusp_partial` and `rusp_layout` as `case` statements over template
  names, which the renderer, mailers and Turbo use.
* Inside templates the compiler rewrites `render` to `view_render`,
  `yield :x` to `rusp_yield(:x)`, `t(".x")` to the full key, `tag(:br)`
  to `rusp_tag_legacy(:br)`, and block helpers (`render ... do`,
  `content_for`, `cache`, `slot`, `turbo_frame_tag`, `link_to`,
  `content_tag`, `tag.x`, `f.fields_for`) receive the output buffer and
  capture their block from it.
* Locale tables, the live-class registry, event dispatch, mailer entry
  points and the preview registry are generated code (`tmp/rusp/locales.rb`,
  `tmp/rusp/live.rb`, `tmp/rusp/mailers.rb`). The channel registry
  (`tmp/rusp/channels.rb`, a `case` over class names) lists
  `Rusp::LiveChannel` and `Turbo::StreamsChannel` only for apps that have
  live classes / use `turbo_stream_from` or `broadcast_*_to`.
