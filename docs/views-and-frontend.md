# Views, frontend and mail

Rusp's view layer has templates, partials, helpers and forms, components
with slots, WebSocket channels, Turbo Streams and Frames, and live
components (server-rendered reactive components over a WebSocket). Everything is compiled ahead of time: `rusp build` turns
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

`<%= %>` escapes (unless the value is a `SafeString`, which helpers
return), `<%== %>` does not, `<%# %>` is a comment, `-%>` trims the
newline.

### Layouts and `content_for`

```erb
<%# a page %>
<% content_for :title, "Products" %>
<% content_for :head do %><%= turbo_include_tag %><% end %>

<%# layouts/application.html.erb %>
<title><%= content_for?(:title) ? yield(:title) : "My app" %></title>
<%= yield :head %>
<%= yield %>
```

`content_for(:x)` without content returns what was stored (or nil).
Controllers choose layouts with `layout "admin"` / `layout false`.

### Partials with locals

```erb
<%= render "products/product", product: p, compact: true %>
<%= render "badge", label: "New" %>                  <%# products/_badge, then application/_badge %>
<%= render partial: "item", collection: @items, as: :entry, spacer_template: "sep" %>
<%= render @products %>                              <%# products/_product for each, product_counter %>
<%= render @product %>
```

Inside a partial:

* the object is a local named after the partial (`product` in `_product`);
* every key passed in `locals:` or as keyword arguments is a named local
  variable (`compact`), `locals` / `local_assigns` hold them all, and keys a
  call did not pass read as `nil`;
* collections add `<name>_counter` (0-based);
* strict locals declare required keys and defaults:

```erb
<%# locals: (label:, tone: "neutral") -%>
<span class="badge badge-<%= tone %>"><%= label %></span>
```

How named locals work: the build scans the app's source for the keys any
`render`, `locals:`, `turbo_stream.*` or `broadcast_*` call passes, and
gives each partial a local variable for those keys it reads. A key that
only ever travels through a variable (`render "x", **opts`) is still in
`locals[:key]`, or declare it with a strict-locals comment.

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

```erb
<% cache @product do %> ... <% end %>          <%# key: products/5-<updated_at> %>
<% cache ["sidebar", current_user_id], expires_in: 300 do %> ... <% end %>
```

The key also includes the template and line of the block and the locale.
Fragments live in `Rusp.cache`, one per worker process.

## Helpers

| Group | Helpers |
|---|---|
| Numbers | `number_to_currency(n, unit:, precision:, delimiter:, separator:, format:)` (locale-aware), `number_to_human_size`, `number_with_precision(n, precision:, delimiter:, strip_insignificant_zeros:)`, `number_to_percentage`, `number_with_delimiter` |
| Dates | `distance_of_time_in_words(from, to, include_seconds:)`, `time_ago_in_words`, `l(time_or_date, format: :long)` — values may be `Time` or the `"YYYY-MM-DD HH:MM:SS"` strings records store |
| Records & URLs | `dom_id(record, prefix)`, `dom_class`, `url_for(record / [parent, child] / string)`, `current_page?(path)`, `link_to` (also with a block), `button_to`, `mail_to(email, name, subject:, body:, cc:)`, named route helpers |
| Text | `truncate`, `excerpt(text, phrase, radius:)`, `highlight(text, phrases, highlighter:)`, `simple_format`, `pluralize`, `cycle(...)`/`reset_cycle`, `strip_tags`, `sanitize(html, tags:, attributes:)` (allowlist; drops scripts, event handlers, `javascript:` URLs), `auto_link` |
| Tags | `tag.div("x", class: ["a", {"b" => cond}], data: {turbo_frame: "_top"}, hidden: false)`, `<%= tag.section(id: "x") do %>...<% end %>`, `tag(:br)`, `content_tag` (also with a block), `class_names` / `token_list`, `button_tag` |
| Assets | `stylesheet_link_tag "app"`, `javascript_include_tag "app", type: "module"`, `image_tag "logo.svg", alt:, size: "32x32"`, `asset_path`, `rusp_javascript_tag`, `turbo_include_tag` |
| Forms | `form_with model:, url:, scope:, method:, multipart: true, class:, id:, data:`; `model: [@post, @comment]` posts to the nested path |
| Pagination | `paginate(collection, param: "page", window: 2)` for anything with `current_page` and `total_pages` (`Rusp::PageInfo.new(current_page:, total_pages:)` is one); other query parameters are kept; labels from `views.pagination.*` |

### Form builder

```erb
<%= form_with model: @product do |f| %>
  <%= f.errors %>                                     <%# all messages %>
  <%= f.label :name %> <%= f.text_field :name %> <%= f.error :name %>
  <%= f.select :kind, [["Physical", "physical"], ["Digital", "digital"]], include_blank: true %>
  <%= f.select :size, %w[S M L], selected: "M", prompt: "Pick one" %>
  <%= f.collection_select :category_id, @categories, :id, :name, prompt: true %>
  <%= f.radio_button :kind, "physical" %>
  <%= f.date_field :released_on %> <%= f.datetime_field :starts_at %> <%= f.file_field :cover %>
  <%= f.fields_for :address, @product.address do |a| %><%= a.text_field :city %><% end %>  <%# product[address][city] %>
  <%= f.fields_for :variants, v, index: i do |vf| %>...<% end %>                     <%# product[variants][0][...] %>
  <%= f.text_area :description, rows: 3 %> <%= f.check_box :published %> <%= f.submit %>
<% end %>
```

Fields with errors get `aria-invalid="true"`; `f.error :attr` renders
`<div class="field-error">Name can't be blank</div>`. `collection_select`
reads the two attributes by name from each record's attribute table (or
uses `[label, value]` pairs), without reflection. `multipart: true` sets
the form's enctype; parsing multipart bodies is the request layer's job.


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

```yaml
# config/locales/fr.yml
fr:
  greeting: "Bonjour, %{name} !"
  inbox:
    one: "%{count} message"
    other: "%{count} messages"
  welcome_html: "Bienvenue <em>%{name}</em>"
  date:
    formats: { long: "%-d %B %Y" }
    month_names: [~, janvier, février, ...]
```

```ruby
t("greeting", name: "Ada")            # interpolation
t("inbox", count: n)                  # zero/one/other (CLDR rules for en-like, fr/pt, ja/zh/ko...)
t(".title")                           # lazy: posts.index.title in posts/index (resolved at build time)
t("x", default: "Fallback")           # or default: :"other.key"
t("welcome_html", name: user_input)   # *_html keys are safe; their values are escaped
l(post.created_at, format: :long)     # time.formats / date.formats, localized %B %b %A %a %p
number_to_currency(9.5)               # number.currency.format.* of the locale

class ApplicationController < Rusp::Controller
  before_action :set_locale
  private
  def set_locale
    self.locale = params[:locale] if params[:locale]   # this request only; unknown locales ignored
  end
end

Rusp.with_locale(:fr) { UserMailer.welcome(u).deliver_now }   # a block (jobs, mail)
I18n.t / I18n.l / I18n.locale / I18n.default_locale = "fr"      # top-level I18n entry points
```

Lookup falls back from `pt-BR` to `pt`, then to the default locale, then
to Rusp's built-in English (formats, `distance_in_words`, number units).
A plural key resolves in the first locale that has it, so a French count
never picks English's `zero` form. A missing key renders as
`<span class="translation_missing" title="translation missing: fr.x">X</span>`
in views and `"translation missing: fr.x"` elsewhere.

`rusp build` flattens the YAML into one `"fr.inbox.one" => "..."` table
compiled into the binary (`build/locales.rb`); YAML is never parsed at run
time (Spinel's bundled YAML runs inside the `rusp` CLI).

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

## Turbo Streams and Frames

The vendored Turbo 8 (MIT, 37signals; `lib/rusp/assets/turbo.min.js`,
license alongside) is embedded when a view calls `turbo_include_tag`.
Without Turbo, `rusp_javascript_tag` (Rusp's own client) applies
`<turbo-stream>` elements, subscribes `<turbo-cable-stream-source>`, and
submits forms marked `data-rusp-stream` with `fetch`.

```ruby
class MessagesController < ApplicationController
  def create
    @message = Message.create(message_params)
    if turbo_stream_request?            # Accept: text/vnd.turbo-stream.html
      render_turbo_stream turbo_stream.update("message_count", html: Message.count.to_s),
                          turbo_stream.replace("message_form", partial: "messages/form", locals: { message: Message.new })
    else
      redirect_to "/messages"
    end
  end

  def destroy
    @message = Message.find(params[:id])
    @message.destroy
    render_turbo_stream                 # app/views/messages/destroy.turbo_stream.erb
  end
end
```

`turbo_stream.append/prepend/replace/update/before/after(target, content = nil, partial:, locals:, html:)`,
`turbo_stream.remove(target)`, `turbo_stream.refresh`; a record as target
means its `dom_id`, a record as content renders its partial. Responses are
`text/vnd.turbo-stream.html; charset=utf-8`.

Broadcasting over Rusp's cable WebSockets (needs `cable "/cable"` in the routes):

```erb
<%= turbo_stream_from "messages" %>     <%# <turbo-cable-stream-source channel="Turbo::StreamsChannel" signed-stream-name=...> %>
```

```ruby
class Message < ApplicationRecord
  include Rusp::Broadcasts
  after_create :announce
  after_destroy :retract

  private

  def announce
    broadcast_append_to "messages"      # renders messages/_message into #messages
  end

  def retract
    broadcast_remove_to "messages"      # removes #message_<id>
  end
end

Rusp::Turbo.broadcast_update_to("room", @room, target: "count", html: "3")   # from anywhere
```

Stream names are signed with `SECRET_KEY_BASE`; `Turbo::StreamsChannel`
rejects anything else. Broadcasts reach every worker process.
`turbo_frame_tag "edit", src: "/x", loading: "lazy"` (or with a block)
renders `<turbo-frame>`.

**`render turbo_stream:`** — this spelling needs one branch in
`Rusp::Controller#render` (lib/rusp/controller/controller.rb, outside this work):

```ruby
# in render's signature: turbo_stream: nil
if !turbo_stream.nil?
  r.body = turbo_stream.is_a?(Array) ? turbo_stream.map(&:to_s).join : turbo_stream.to_s
  r.content_type = TURBO_STREAM_CONTENT_TYPE
elsif !json.nil?
```

Until then use `render_turbo_stream`, which does the same.

## Live components (Rusp::Live)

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

Client attributes: `rusp-click="event"`, `rusp-submit="event"` (on a form:
its fields are the params), `rusp-change="event"` (on an input or a form;
text inputs debounce 150 ms, `rusp-debounce="ms"` to change),
`rusp-value-<name>="..."` (extra params), `rusp-ignore` (the client never
patches this element).

How it runs:

1. `live_render` mounts the component, renders it into the page, and
   signs the class name, mount params and DOM id into a token.
2. `rusp.js` subscribes to `Rusp::LiveChannel` with the token over the
   cable WebSocket. The worker holding the socket mounts the
   component again (`connected?` is now true) and keeps it in memory for
   the life of the socket.
3. Each event runs its handler; the component re-renders; the server sends
   the HTML only when it changed, plus queued `push_patch(to:)`
   (`history.pushState`), `push_navigate(to:)` and `push_event`.
4. The client morphs the HTML into the DOM: unchanged nodes stay, a
   focused input keeps its value and caret.
5. `Rusp::Live.broadcast(topic, hash)` reaches every subscribed component
   in every worker: the client receives it and hands it back to its own
   component's `handle_info`, so the state change happens in the worker
   that owns the component.

`rusp build` lists each class's public methods (`events :inc, :tick`)
and writes `rusp_dispatch` as a `case` over the event names (methods
without parameters are called without them), plus the registry of live
classes (`Rusp.live_build`). Event names the class does not list go to
`handle_event`; nothing is ever sent by a computed name.

Limits: state lives in one worker's memory per socket and is rebuilt from
the signed mount params on reconnect; the diff is "full HTML, sent only
when changed, morphed by the client", with no split into static and dynamic
parts; `every` timers run in the browser; `push_patch` does not call a
`handle_params`.

## Mail

```ruby
class UserMailer < Rusp::Mailer
  default from: "hello@example.com", reply_to: "support@example.com"

  def welcome(user)
    @user = user
    attachments["terms.txt"] = File.read("terms.txt")
    mail to: user.email, subject: t("mail.welcome.subject", name: user.name)
  end
end

UserMailer.welcome(user).deliver_now      # or deliver_later
```

`app/views/user_mailer/welcome.html.erb` and `welcome.text.erb` are both
rendered (multipart/alternative); `layouts/mailer.html.erb` and
`layouts/mailer.text.erb` wrap them when present (`layout "other"` in the
mailer to change). Mail views see every helper; `*_url` helpers use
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

### JavaScript: import maps

JavaScript with no Node and no bundler: the
browser loads ES modules, and an import map tells it where each bare name
lives.

```ruby
# config/importmap.rb
pin "application"                                    # app/javascript/application.js
pin "@hotwired/turbo", to: "turbo.min.js"            # vendor/javascript/, or Rusp's own Turbo 8
pin "chart", to: "https://cdn.jsdelivr.net/npm/chart.js@4/+esm", preload: false
pin_all_from "app/javascript/controllers", under: "controllers"
```

```erb
<%# app/views/layouts/application.html.erb, in <head> %>
<%= javascript_importmap_tags %>          <%# or javascript_importmap_tags "admin" %>
```

```js
// app/javascript/application.js
import "@hotwired/turbo"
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
3. turns Vite's manifest into tables (`build/vite.rb`) for the helpers
   below, and its digest into Inertia's asset version.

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
there is no API to write:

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
* **Validation errors:** `inertia_errors(hash_or_record_errors)` keeps them
  in the session for the next Inertia page, as `props.errors` (one message
  per attribute, as the adapters' `useForm` expects), under
  `X-Inertia-Error-Bag`'s name when the client sends one.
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
directly) and an `inertia_share do` block to a method, by `rusp build`;
props go out through Rusp's JSON encoder (records through their
`to_json`). Not implemented: server-side rendering (it would need Node
beside the binary), deferred and merge props, history encryption (sent as
`false`).

### Development: `rusp server`

`rusp server` starts the frontend's dev server beside the app: Vite with
your config plus Rusp's (port 5173, or `RUSP_VITE_PORT`; `base`;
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
  `__l_application`); `build/views.rb` also defines `rusp_view`,
  `rusp_partial` and `rusp_layout` as `case` statements over template
  names, which the renderer, mailers and Turbo use.
* Inside templates the compiler rewrites `render` to `view_render`,
  `yield :x` to `rusp_yield(:x)`, `t(".x")` to the full key, `tag(:br)`
  to `rusp_tag_legacy(:br)`, and block helpers (`render ... do`,
  `content_for`, `cache`, `slot`, `turbo_frame_tag`, `link_to`,
  `content_tag`, `tag.x`, `f.fields_for`) receive the output buffer and
  capture their block from it.
* Locale tables, the live-class registry, event dispatch, mailer entry
  points and the preview registry are generated code (`build/locales.rb`,
  `build/live.rb`, `build/mailers.rb`). The channel registry
  (`build/channels.rb`, a `case` over class names) lists
  `Rusp::LiveChannel` and `Turbo::StreamsChannel` only for apps that have
  live classes / use `turbo_stream_from` or `broadcast_*_to`.
