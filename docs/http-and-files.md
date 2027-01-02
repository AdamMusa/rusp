# HTTP, files and security

Routing, controllers, cookies, sessions and responses work as the Rails
Guides describe them ([Routing](https://guides.rubyonrails.org/routing.html),
[Action Controller Overview](https://guides.rubyonrails.org/action_controller_overview.html)).
This page covers what Rusp adds or does differently at the HTTP layer:
routing internals, uploads, stored files and their services, middleware,
streaming, signed URLs, security defaults, cookie and password formats,
and outbound requests. The
example app `examples/files` uses all of it, and `test/http_feature_test.rb`
tests it.

Everything here is lazy. A request that doesn't use a feature pays nothing
for it, apart from one precomputed string of security headers on each
response.

## Routing

`config/routes.rb` is the Rails routing DSL (resources, nesting, `shallow:`,
namespaces, scopes, concerns, `redirect`, segment and request constraints,
`*glob` segments). It runs once at boot; the result is a Hash of static
paths (one lookup per request) and a segment trie for paths with `:param`
and `*glob` segments. A route pointing at a controller or action that does
not exist fails at boot, not at the first request. `rusp routes` (or
`bin/<app> routes`) prints the table, constraints included.

* **Route helpers**: `rusp build` writes a method for every `*_path` /
  `*_url` name the app's code uses; a helper no route has raises
  `NameError` naming the route. Nested resources also answer to the short
  names Rusp used before (`comments_path`) when no other route took them.
* **Request constraints** take a String or Regexp for `subdomain:`, `host:`
  and `domain:`, a lambda, or an object of a `Rusp::RouteConstraint`
  subclass (`matches?(request)`); a failed constraint falls through to the
  next route of the same verb and path. `RUSP_TLD_LENGTH=2` makes
  `request.subdomain` right for domains such as example.co.uk.
* **API versions in headers**, which Rails does not have:

  ```ruby
  api_version 2 do                       # V2::PostsController
    resources :posts
  end
  api_version 1, default: true do        # V1::PostsController, and requests that name no version
    resources :posts
  end
  ```

  A request names its version with `X-API-Version: 2` (`header:` names
  another), `Accept: application/vnd.myapp.v2+json` or `Accept:
  application/json; version=2`, or `?api_version=2` (`param:`); a version no
  block declares is a 404. `module:`, `path:` and `as:` change the controller
  module, a path prefix and a helper prefix.
* `cable "/cable"` mounts the WebSocket endpoint; `health_check "/up"`
  renames the health check (`health_check false` removes it).
* `/posts/1.json` matches `/posts/:id` with `request.format == :json`, as if
  every route ended in an optional `(.:format)`.

## Uploads (multipart/form-data)

```erb
<%= form_with model: @user, multipart: true do |f| %>
  <%= f.file_field :avatar, accept: "image/*" %>
  <%= f.file_field :photos, multiple: true %>
<% end %>
```

```ruby
p = params.require(:user)
file = p.file(:avatar)          # Rusp::UploadedFile or nil
files = p.files(:photos)        # Array (field "user[photos][]")
file.original_filename          # sanitized: no path, no control characters
file.content_type               # as the browser sent it
file.size
file.read                       # the bytes (binary)
file.path                       # a temp file holding the bytes
```

* Text fields of a multipart form go into `params` exactly like
  urlencoded fields (`post[title]`, `_method`, `authenticity_token`).
  `require` and `permit` carry the files along with the text.
* The body is parsed only when something reads params (or
  `request.multipart`) and the Content-Type is `multipart/form-data`.
* A file larger than `RUSP_UPLOAD_MEMORY_BYTES` (default 1 MiB) goes to
  a temp file in `$TMPDIR` while parsing. Temp files are deleted once the
  response is built, so attach or copy anything you keep.
* Limits: `RUSP_MAX_BODY_BYTES` (default 8 MiB) for the whole body (413),
  `RUSP_MAX_MULTIPART_PARTS` (default 128) for the number of parts (413).
  These are 400s: a missing or malformed boundary, a part without a name,
  or a body cut short.

## Stored files (Rusp::Storage)

```ruby
class User < ApplicationRecord
  has_one_attached :avatar
  has_many_attached :photos          # dependent: false keeps files on destroy
end

user.avatar.attach(file)                                   # an UploadedFile
user.avatar.attach(data: bytes, filename: "a.png", content_type: "image/png")
user.photos.attach_all(params.require(:user).files(:photos))
user.avatar.attached?
user.avatar.url                                            # signed, expires
user.avatar.url(disposition: "attachment", expires_in: 3600)
user.avatar.variant(resize: "100x100").url                 # fit within, never enlarge
user.avatar.variant(resize: "800x800", format: "webp").url
user.avatar.filename / content_type / byte_size / download
user.avatar.purge                                          # delete row + file
user.photos.each { |blob| blob.url }
```

* `rusp build` generates the `avatar`/`photos` readers and writers. It
  also generates `save` and `destroy` overrides, which attach files given
  to a new record once it has an id and purge files when the record is
  destroyed. This happens in `compile_attachments` in `cli/rusp.rb`,
  output in `tmp/rusp/attachments.rb`.
* The files live under `RUSP_STORAGE_PATH` (default `storage/`), keyed
  by the SHA-256 of their bytes, so identical uploads share one file.
  The rows live in `storage_blobs` and `storage_attachments`, which a
  framework migration creates.
* URLs look like `/rusp/storage/<token>/<filename>`. The token is
  signed with HMAC-SHA256 over the blob id, the variant, the expiry and
  the disposition, so it can't be forged or extended.
  `RUSP_STORAGE_URL_TTL` (default 300 s) sets how long a URL lasts. The
  expiry is rounded up to a window, so a page rendered twice gets the
  same URL and browser caching still works.
* Responses carry Content-Type, Content-Disposition (an ASCII fallback
  plus RFC 6266 `filename*`), a strong ETag (304 on a match), a single
  byte range per request (206, or 416 when the range can't be
  satisfied), and `Cache-Control: private`.
* Only images, audio, video, PDF and plain text are ever served inline.
  HTML, SVG and anything else is sent as an attachment, so an uploaded
  file can't run script on your origin.
* Variants are made inside the binary by `Rusp::Image`
  (`lib/rusp/storage/image.rb`, C compiled in with the app): no image
  tool or library has to be installed, and nothing is spawned.
  * Reads PNG (every colour type and bit depth, palette transparency,
    interlaced), JPEG (baseline and progressive, greyscale, CMYK, restart
    markers), GIF (the first frame, with transparency) and lossless WebP.
  * Writes PNG, JPEG (quality 85, 4:2:0, transparency flattened onto
    white), GIF (up to 256 colours, 1-bit transparency) or WebP
    (lossless).
  * EXIF orientation is applied, as `magick -auto-orient` and vips do.
    The image fits within the box with its aspect kept and is never
    enlarged. Downscaling averages each output pixel's area.
  * A JPEG is decoded at 1/2, 1/4 or 1/8 of its size when the target
    allows. A 2000x1500 photo becomes a 400x300 JPEG in about 35 ms of
    CPU.
  * Lossy WebP, arithmetic-coded or 12-bit JPEG, HEIC and other formats
    are not read: their variants answer 422, as does a file that is not
    an image.
  * Uploads are untrusted: images are limited to 16384 pixels a side and
    50 megapixels, and a malformed file answers 422.
  * A variant is made on its first request and cached under
    `storage/variants/`. Making it blocks that worker while it runs.
* Keyed files: `Rusp::Storage.put("reports/q3.csv", csv)`,
  `get`, `exists?`, `delete`, `path`.

### Direct uploads

```ruby
# config/application.rb
Rusp.direct_uploads max_size: 100 * 1024 * 1024
```

```erb
<%= javascript_include_tag "rusp-direct-upload" %>        <%# in the layout %>
<%= f.file_field :avatar, direct_upload: true %>
```

```ruby
sid = params.require(:user)[:avatar].to_s                   # the blob's signed id
@user.avatar.attach(signed_id: sid) unless sid.empty?
```

Direct uploads: on submit, `rusp-direct-upload.js`
hashes each file (SHA-256, in the browser), asks `POST
/rusp/storage/direct_uploads` (CSRF-protected like any form post) for a
blob, PUTs the bytes where the answer says, and submits the form with the
blob's signed id in place of the file. With S3 the PUT goes straight to
the bucket: a presigned URL (10 minutes) whose signature covers the
content type, the length and the `x-amz-checksum-sha256` header, so S3
refuses any other bytes. On the disk service it goes to
`/rusp/storage/direct/<signed token>`, which checks the size and the
SHA-256 (a direct upload's key is random, not the digest: knowing a
file's digest must not give its bytes) before
keeping anything; its size is bounded by `RUSP_MAX_BODY_BYTES` too.
`Blob#signed_id` / `Rusp::Blob.find_signed` are the signed references
(HMAC, keyed from SECRET_KEY_BASE); a forged one is a 404. Events on the
input: `direct-upload:start`, `direct-upload:end`, `direct-upload:error`.

## S3 and S3-compatible storage

```ruby
# config/application.rb: compiles the S3 service in and makes it the default
Rusp.storage_service :s3          # or :disk, with RUSP_STORAGE_SERVICE=s3 in production
```

```
RUSP_STORAGE_SERVICE=s3            # overrides Rusp.storage_service at run time
S3_BUCKET=my-app-uploads
S3_REGION=eu-west-1                 # default us-east-1 ("auto" for Cloudflare R2)
S3_ACCESS_KEY_ID=...  S3_SECRET_ACCESS_KEY=...   (or AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY)
S3_ENDPOINT=https://<account>.r2.cloudflarestorage.com   # R2, MinIO, B2, Spaces, Wasabi...
S3_FORCE_PATH_STYLE=1               # http://host/bucket/key (MinIO, most local stores)
S3_PREFIX=uploads/                  # optional key prefix
```

With the S3 service, attachments and keyed files (`Rusp::Storage.put`,
`get`, `exists?`, `delete`; under `files/`) live in the bucket, written
and read with AWS Signature Version 4 (the `s3` integration,
`lib/rusp/integrations/s3`, over
Rusp's own HTTP and TLS clients; checked against Amazon's published
examples in `lib/rusp/integrations/s3/test/unit/s3_test.rb`). Blob URLs stay the app's own
signed `/rusp/storage/...` URLs, so expiry and access stay under the app's
control; they answer with a 302 to a presigned GET URL for the rest of the
URL's lifetime, carrying the content type and disposition, so the bytes
never pass through a worker. Variants are made from a local copy (cached
under `storage/cache/`) and cached locally like on disk; `purge` deletes
the object when no other blob shares it. `Rusp::S3.put/get/head?/delete`
and `Rusp::S3.presigned_url(key, seconds, disposition:, content_type:)`
can be used directly. `test/http_feature_test.rb` runs a second server
against a fake S3 that checks every signature.

## Google Cloud Storage

```ruby
# config/application.rb: `rusp build` compiles the gcs integration in
Rusp.storage_service :gcs
```

```
GCS_BUCKET=my-app-uploads
GOOGLE_APPLICATION_CREDENTIALS=/etc/keys/sa.json     # a service-account JSON key; or GCS_CREDENTIALS=<path>,
                                                     # or GCS_CREDENTIALS_JSON='{...}' (the key itself)
                                                     # none of these: the GCE / Cloud Run / GKE metadata server
GCS_PREFIX=uploads/                                  # optional key prefix
GCS_SCOPE=https://www.googleapis.com/auth/devstorage.read_write   # the default
GCS_ENDPOINT=http://127.0.0.1:4443                   # emulators, tests (STORAGE_EMULATOR_HOST works too)
GCE_METADATA_HOST=metadata.google.internal           # the default; GCS_IAM_ENDPOINT for signBlob (tests)
```

The `gcs` integration (`lib/rusp/integrations/gcs`):

* **Credentials** (`Rusp::GoogleAuth`). With a service-account key, Rusp
  signs a JWT (RS256, `iss` the account, `aud` the key's `token_uri`,
  `scope`, one hour) and trades it at the token endpoint for an OAuth 2.0
  access token (RFC 7523). The token is cached per process and fetched
  again a minute before it expires (about once an hour). Without a key, the
  token comes from the metadata server (`Metadata-Flavor: Google`).
* **Requests** go to the XML API (`PUT/GET/HEAD/DELETE
  https://storage.googleapis.com/<bucket>/<object>`) with the bearer token.
* **Blob URLs** redirect to a **V4 signed URL** (`GOOG4-RSA-SHA256`, with
  `response-content-disposition` and `response-content-type`), valid for the
  rest of the app URL's lifetime. The signature is RSA-SHA256 with the
  account's key, made in timing-safe C (`Rusp::RSA`, below). The URL's date
  is the start of the minute and its lifetime is rounded up to a minute, so
  repeated requests within a minute reuse one cached URL. A busy blob costs
  one signature a minute (about 5 ms of CPU for a 2048-bit key). With
  metadata-server credentials, signatures go through the IAM Credentials
  `signBlob` API. The instance's account needs
  `roles/iam.serviceAccountTokenCreator` on itself.
* **Direct uploads** get a signed `PUT` whose signature covers
  `Content-Type` and `x-goog-if-generation-match: 0`. That header makes the
  URL create-only: it cannot replace an existing object. GCS cannot check
  the browser's SHA-256, so each direct upload gets a random key instead of
  the content address. One client's upload therefore never replaces another
  blob's bytes. The bucket needs a CORS rule allowing `PUT` with those two
  headers from your origin.
* `Rusp::GCS.put/get/head?/delete`, `Rusp::GCS.signed_url(key, seconds,
  disposition:, content_type:)` and `Rusp::GoogleAuth.access_token` (for
  other Google APIs) can be used directly.

Every call blocks the calling worker for one HTTPS round trip, as S3 does.
`lib/rusp/integrations/gcs/test/gcs_feature_test.rb` runs a Spinel-compiled
client against fake Google services. The fakes verify the JWT's RS256
signature and claims, the bearer tokens, every V4 signed URL (rebuilt from
the request and checked with the account's public key), the metadata
server's header and `signBlob`. `test/storage_services_feature_test.rb`
runs `examples/files` on GCS end to end.

### RSA signing (Rusp::RSA)

`lib/rusp/crypto/rsa.rb` signs with RSA private keys:

* `PrivateKey.from_pem(text)` reads PKCS #8 and PKCS #1 keys;
* `sign_pkcs1(hash, data)` makes RS256/384/512 signatures;
* `sign_pss(hash, data)` makes PS256/384/512 signatures (MGF1, salt as long
  as the hash).

The private operation is C, and its timing does not depend on the key or
the input:

* Montgomery multiplication on 64-bit limbs; the final subtraction is
  chosen by a mask, not a branch.
* Fixed 4-bit windows: every window squares four times and multiplies once,
  and its table entry is read by scanning the whole table with masks.
* CRT, with the inputs reduced by Montgomery reduction rather than division.
* Base blinding with a random r. The pair (r^e, r^-1) is computed with
  Fermat inversions in each prime, then squared after each use and made
  afresh every 32 signatures, as OpenSSL does.
* The signature is checked with the public exponent before it is returned,
  so a fault cannot leak a factor.
* Secrets are wiped before returning.

`test/unit/rsa_test.rb` compares signatures with known answers made by
OpenSSL (PKCS #1 v1.5 is deterministic) and checks PSS with the verifier.
The GCS tests verify the signatures with OpenSSL, and the `gcp_key` fuzz
target feeds mutated key files and keys to the parser and signer under
ASan and UBSan. A 2048-bit signature takes about 5 ms; OpenSSL's assembly
takes 0.7 ms.

## Azure Blob Storage

```ruby
# config/application.rb: `rusp build` compiles the azure integration in
Rusp.storage_service :azure
```

```
AZURE_STORAGE_ACCOUNT=myaccount
AZURE_STORAGE_ACCESS_KEY=<base64 account key>
AZURE_STORAGE_CONTAINER=uploads
# or AZURE_STORAGE_CONNECTION_STRING="DefaultEndpointsProtocol=https;AccountName=...;AccountKey=...;EndpointSuffix=core.windows.net"
AZURE_STORAGE_ENDPOINT=http://127.0.0.1:10000/devstoreaccount1   # Azurite, sovereign clouds, tests
AZURE_STORAGE_PREFIX=uploads/                                     # optional key prefix
```

The `azure` integration (`lib/rusp/integrations/azure`):

* **Requests** use the Blob REST API (`x-ms-version: 2022-11-02`). Each is
  signed with Shared Key: an HMAC-SHA256 of the canonical string (verb,
  standard headers, `x-ms-*` headers, the canonical resource) under the
  account key.
* **Blob URLs** redirect to a read-only service SAS (`sp=r`, `rscd` and
  `rsct` for the disposition and type, five minutes of clock skew allowed).
* **Direct uploads** get a create-only SAS (`sp=c`: it cannot overwrite a
  blob), with `x-ms-blob-type: BlockBlob`, and a random key as with GCS.
  The container needs a CORS rule for `PUT` with `x-ms-blob-type` and
  `Content-Type`.
* `Rusp::Azure.put/get/head?/delete` and `Rusp::Azure.sas_url(key,
  seconds, permissions:, disposition:, content_type:)` can be used directly.

The account key never leaves the process. Every call blocks the calling
worker for one round trip.
`lib/rusp/integrations/azure/test/azure_feature_test.rb` checks every
Shared Key signature and SAS against a fake Blob service, and
`test/storage_services_feature_test.rb` runs `examples/files` on Azure.

## Mirrors

```ruby
# config/application.rb
Rusp.storage_service :mirror, primary: :disk, mirrors: [:s3, :gcs]
```

The mirror service is for moving between providers
without downtime or keeping a second copy:

* Writes (`attach`, `Rusp::Storage.put`, `purge`) go to the primary, then
  to each mirror, in the calling worker.
* Reads, URLs and variants come from the primary.
* A direct upload goes to the primary. When it is attached, the job runner
  copies it to the mirrors (`Rusp::StorageMirrorJob`, queue `storage`,
  retried with backoff), as `mirror_later` does.
* `Rusp::StorageMirror.sync(key)` copies one blob to the mirrors that lack
  it, for backfills.
* `RUSP_STORAGE_PRIMARY` and `RUSP_STORAGE_MIRRORS` (comma-separated)
  override the configuration at run time.
* The services named must be compiled in. Name them in `config/application.rb`:
  `Rusp.storage_service :disk, also: [:s3]` compiles S3 in for
  `RUSP_STORAGE_SERVICE=s3` to pick at run time. The disk is always
  compiled in.

`lib/rusp/storage/mirror.rb` is core and is compiled only when
`config/application.rb` names `:mirror`. `test/storage_services_feature_test.rb`
runs disk to GCS and Azure.

### Storage services are a registry

The disk service is built in, and every other service registers itself.
A service subclasses `Rusp::StorageService` and implements:

* `put`, `get`, `exists?` and `delete`;
* `url`, a signed GET URL, or `""` to serve through the app;
* `put_url` and `put_headers`, for direct uploads;
* `verifies_sha256?`, `local?` and `local_path`.

It registers itself when it loads, with
`Rusp.register_storage_service("name", service)`. The S3, GCS and Azure
integrations do exactly that. A service of your own works the same way
(see [integrations.md](integrations.md)).

## App-wide middleware

```ruby
# app/middleware/request_stamp.rb
class RequestStamp < Rusp::Middleware
  def before(request)                 # nil: go on; a Response: answer with it
    return respond(403, "Blocked\n") if request.path.start_with?("/wp-admin")
    nil
  end

  def after(request, response)        # change the response in place
    response.headers["X-Served-By"] = "shop"
  end
end

# config/application.rb
Rusp.use RequestStamp.new
```

App-wide middleware: code that sees every request before routing and every response after it
(static files, 404s, CORS and the controller included). `before` hooks run
in the order middleware was added; the `after` hooks of those whose
`before` ran then run in reverse order, also for a response a `before`
returned. Host authorization and maintenance mode come first. An exception
in a hook is a 500. `app/middleware/` is loaded before `config/application.rb`;
with no middleware a request pays one empty-array check. For per-controller
logic, use `before_action`.

### Rack middleware

A middleware written for Rack (`initialize(app, *args)`, `call(env)` answering
`[status, headers, body]`) is registered as in a Rails app, and runs in
front of Rusp's own path (`Rusp.use` middleware, CORS, routing, the
controller):

```ruby
# config/application.rb (or an initializer; a gem's Railtie: app.middleware.use)
config.middleware.use StampMiddleware, "x-stamp"
config.middleware.insert_before StampMiddleware, OuterMiddleware
# also: unshift, insert_after, delete, swap
```

`rusp build` reads the registrations from config/application.rb,
config/app.rb, config/environments/<env>.rb (each kept for its
environment: the binary builds that middleware in only when `RUSP_ENV`
names it), config/initializers/*.rb and the Gemfile's gems, and
compiles the chain once (tmp/rusp/rack_stack.rb, literal `Klass.new(app,
args)` calls, the first registered outermost; an anchor that is not in the
chain, one of the framework's own middleware names, places the class
outermost). The env is read from the request Rusp already parsed:
`REQUEST_METHOD`, `PATH_INFO`, `QUERY_STRING`, `REQUEST_URI`, `SERVER_NAME`,
`SERVER_PORT`, `REMOTE_ADDR`, `rack.url_scheme`, `rack.input`,
`CONTENT_TYPE`, `CONTENT_LENGTH` and `HTTP_*`, each when a middleware asks;
only keys a middleware writes are stored. The innermost app answers
Rusp's response as the triple without a copy (its status, its headers
table, a body that writes its bytes); a middleware's own triple becomes a
new response. A registration with a block (`config.app_middleware.use
Warden::Manager do |config| ... end`) passes the block to the
middleware's constructor; one of a class named by an expression is
reported and left out.

`env["rack.session"]` is the request's session, the controller's own:
opened when first used, read from the cookie when a key is read
(`loaded?` says whether it was), and committed once on the final
response, so what a middleware writes after the controller ran (or
deletes) is kept. `ActionDispatch::Request.new(env)` (with the provided
controller API) answers `session`, `headers["X-Name"]`, `path`, the
method predicates and `xhr?` from the same env.

An app (and its gems) that registers none has none of this: no stack
file and no Rack code (lib/rusp/server/rack.rb, which puts the chain in
the request path, is loaded only with a chain), so its binary is the same
as without the feature.

## Controller callbacks

`before_action`, `around_action`, `after_action` and their `prepend_`,
`append_` and `skip_` forms run as in Rails. `rusp build` numbers each
class's callbacks and calls them through a `case` over integers; each
route's chain is resolved at boot.

## Content negotiation

`respond_to` works as in Rails. The format comes from a path suffix or the
Accept header (q-values honoured; `*/*` picks the first format declared, and
counts as `:html` for a browser); a request accepting none of the formats
gets 406. `request.format` is one of `:html`, `:json`, `:xml`, `:text`,
`:csv`, `:js`.

## Caching and downloads

`fresh_when`, `stale?`, `expires_in`, `send_data` and `send_file` work as in
Rails ([Caching guide](https://guides.rubyonrails.org/caching_with_rails.html#conditional-get-support)).
Differences: the ETag of `fresh_when`/`stale?` also covers the build (a
digest of `app/`) and, when the request has a session, everything in it,
so two people on one browser never get each other's 304; `expires_in`
takes seconds ([caching.md](caching.md)). `send_data` and `send_file` honour Range (206/416) and If-None-Match
(304). `send_file` reads only the requested range from disk, sets
Last-Modified, and answers 404 if the file is missing. A file (or range)
larger than 512 KB is not read into memory: the event loop sends it in
256 KB pieces as the socket drains (`Rusp::FileStream`), so a slow
download holds one piece, not the file. Stored-file (blob) downloads go the
same way.

## Streaming responses

```ruby
class EventsController < ApplicationController
  include ActionController::Live                 # or Rusp::Streaming

  def ticker                                     # server-sent events
    sse = Rusp::SSE.new(response.stream, event: "tick", retry: 2000)
    10.times do |i|
      sse.write({ n: i })                        # event: tick\ndata: {"n":0}\n\n
      sleep 1                                    # the event loop serves others meanwhile
    end
  ensure
    sse&.close
  end

  def feed                                       # broadcasts as events
    sse = Rusp::SSE.new(response.stream)
    sse.each_message("notifications:#{current_user.id}", heartbeat: 15) do |payload|
      sse.write(payload, event: "notification")
    end
  end

  def log                                        # plain chunks
    response.headers["Content-Type"] = "text/plain"
    response.stream.write "starting\n"
    Import.each_step { |s| response.stream.write "#{s}\n" }
  ensure
    response.stream.close
  end

  def export                                     # send_stream
    send_stream(filename: "notes.csv") do |stream|
      stream.write "id,title\n"
      Note.find_each { |n| stream.write "#{n.id},#{n.title}\n" }
    end
  end
end
```

Rusp runs a Live action on a fiber
of the event loop that took the request, so a thousand open event streams
cost a thousand small fiber stacks, not a thousand threads, and never
block the loop:

* The first `write` (or `sleep`, or wait) commits the head: status,
  headers and the session/flash cookies as they are then, with
  `Transfer-Encoding: chunked` (an HTTP/1.0 client gets a body that ends
  with the connection), `Cache-Control: no-cache`, the security headers.
  A render after that is a double render. An action of a Live controller
  that never writes (a redirect, a render, a halting `before_action`) is an
  ordinary response, and an exception before the first write an ordinary
  500 or `rescue_from`.
* `write` buffers; when 64 KB wait that the socket has not taken, the
  fiber yields and resumes once it has (backpressure: a slow client holds
  the producer back, not memory). `sleep n` in a Live controller yields to
  the loop and resumes after n seconds (to the loop's 100 ms tick).
* `response.stream.subscribe("name")` and `receive(timeout:)` (or
  `Rusp::SSE#each_message`) wait for broadcasts: `Rusp.broadcast`,
  `broadcast_*_to` (Turbo Streams), cable channel broadcasts, from any worker, a job
  or a runner (through the cross-worker hub).
* When the client disconnects, the pending `write`, `sleep` or `receive`
  raises `Rusp::ClientDisconnected` (also reachable as
  `ActionController::Live::ClientDisconnected`), so `ensure` blocks run; an error after the head
  is logged and the body cut short (no last chunk).
* Server-sent event fields: `event:`, `id:`, `retry:` per stream or per
  write; data split on newlines; CR/LF in an event name or id removed.
  `sse.comment("x")` writes a keep-alive comment.
* Only apps whose code names `ActionController::Live`, `Rusp::Streaming`,
  `Rusp::SSE` or `send_stream` compile it. For every other response the
  loop pays one nil check (`Response#stream`).

Limits: with `RUSP_THREADS` > 1, broadcasts reach streams on the
worker's first loop at once and on its others within the 100 ms tick. A
stream holds its request's uploads only until the first yield.

## Responses and redirects

`head`, status symbols and `redirect_to` work as in Rails. `redirect_to`
raises `Rusp::UnsafeRedirectError` for a URL on another host (including
`//host`, `/\host` and non-http schemes) unless `allow_other_host: true`;
`redirect_back` uses the Referer only when it is this site.

## Signed URLs

```ruby
url = signed_url(unsubscribe_path(user), expires_in: 7 * 86_400)   # controllers, views, mailers: Rusp.signed_url
# => "/users/5/unsubscribe?expires=1798704000&signature=9f2c..."

class UnsubscribesController < ApplicationController
  require_valid_signature only: [:show]      # 403 unless the URL is signed and not expired
end
request_signature_valid?                     # the same test, by hand
```

The signature is an
HMAC-SHA256 (keyed from SECRET_KEY_BASE; SECRET_KEY_BASE_FALLBACKS still
verify) over the path and query up to `signature`, so changing the path,
a parameter or the expiry breaks it. No table, no session; the host is
not signed. Without `expires_in:` the link does not expire.

## Request details

`request.ip` (RUSP_TRUST_PROXY=1 uses X-Forwarded-For),
`request.format`, `request.subdomain` / `subdomains` / `domain`
(tld_length 1), `request.host_name`, `request.port`, `request.ssl?`
(X-Forwarded-Proto behind a trusted proxy), `request.url`,
`request.content_type_param("boundary")`.

## Security defaults

* **Security headers** on every response: `X-Content-Type-Options:
  nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy:
  strict-origin-when-cross-origin`. Change them at boot with
  `Rusp.security_headers "X-Frame-Options" => "DENY"` (`nil` removes a
  header) and `Rusp.content_security_policy "default-src 'self'"`
  (`report_only: true` for the report-only header). A header that an
  action sets itself replaces the default. `RUSP_SECURITY_HEADERS=0`
  turns them all off.
* **Host authorization**: with `RUSP_HOSTS=example.com,.example.com`
  (or `Rusp.allow_hosts`), a request whose Host isn't listed gets 403.
  This stops DNS rebinding. A leading dot also matches subdomains, and
  `*` matches anything.
* **CSRF is on by default** for every controller (since the security
  audit): non-GET/HEAD requests need the authenticity token
  (or pass the chosen header strategy). JSON APIs that authenticate with
  tokens say `skip_forgery_protection`.
* **CSRF without tokens**: `protect_from_forgery using: :header_only`
  trusts the browser's `Sec-Fetch-Site` header (Fetch Metadata).
  `same-origin` passes, `cross-site` and `same-site` are refused,
  and without the header the Origin must match the Host.
  `using: :header_or_legacy_token` uses the header when the browser sends
  it and the authenticity token when it doesn't. The default stays
  `:token`, and `RUSP_CSRF_STRATEGY` changes the default for every
  controller.
* **HTTP Basic**: `http_basic_authenticate_with name:, password:,
  realm:, only:, except:`. Credentials are compared as SHA-256 digests in
  constant time. Also available: `authenticate_with_http_basic { |u, p| }`,
  `authenticate_or_request_with_http_basic`,
  `request_http_basic_authentication`.

## Cookies and the session

`cookies.signed`, `cookies.encrypted` and `session` work as in Rails;
their formats are Rusp's own. Session options are set in `config/app.rb`:

```ruby
Rusp.session_options expire_after: 14 * 86_400, secure: true, same_site: "Strict"
```

* The session is an encrypted cookie (`_rusp_session`). It used to be
  a signed one; a signed session from before the change is read once and
  then rewritten encrypted.
* Encryption is AES-256-GCM with a fresh 96-bit IV per message. The key
  is derived from `SECRET_KEY_BASE` with HKDF-SHA256. The cookie name is
  bound in as associated data, so a value can't be moved to another
  cookie. An expiry is stored inside the encrypted payload and checked on
  every read, whatever the browser does with Max-Age.
* `expire_after` (or `RUSP_SESSION_EXPIRE_AFTER`) is a sliding expiry.
  The cookie is refreshed at most once a minute.
* **Key rotation**: put the old secrets in `SECRET_KEY_BASE_FALLBACKS`
  (comma-separated). Encrypted cookies, signed cookies and storage URLs
  made with an old secret are still accepted, and a session read this way
  is re-encrypted under the current secret.
* The AES-GCM implementation is Rusp's own (`lib/rusp/crypto/aes_gcm.rb`), as
  is everything else Rusp needs (JSON, Base64, digests, random bytes,
  sockets, TLS: see "Rusp over the OS" in the README); no Spinel package
  is loaded (loading `openssl` alone would link the threaded runtime,
  which costs every request about 0.8 µs). On macOS the AES block cipher
  is CommonCrypto (hardware AES). Elsewhere it's a portable table-based
  AES. The GCM mode and GHASH (a constant-time multiply) are in the same
  file. The test suite decrypts and forges cookies with OpenSSL to check
  it.

## Passwords (bcrypt)

`include Rusp::SecurePassword` (has_secure_password) writes bcrypt
digests (`$2a$`, cost 12; `RUSP_BCRYPT_COST` changes the cost), the
standard bcrypt format (Modular Crypt Format). It verifies `$2a$`, `$2b$` and
`$2y$` hashes, so a database of bcrypt digests made elsewhere keeps working. It also
verifies Rusp's older `pbkdf2$...` digests.
`user.password_digest_outdated?` tells you when to re-save a password
after login. The EksBlowfish core is C (Spinel FFI). It is checked against
the OpenBSD test vectors and the bcrypt gem. Use it directly through
`Rusp::BCrypt.create(pw)` / `Rusp::BCrypt.verify(pw, digest)`. A cost-12
hash takes about 0.25–0.5 s and blocks the worker it runs on.

## Outbound HTTP (Rusp::HTTP)

```ruby
require_relative ".../lib/rusp/net/http_client"   # in config/application.rb
res = Rusp::HTTP.get("https://api.example.com/items", headers: { "Authorization" => "Bearer #{t}" })
res.status; res.ok?; res.headers; res["content-type"]; res.body; res.json
Rusp::HTTP.post(url, json: { event: "paid" }, timeout: 5)
Rusp::HTTP.post(url, form: { "a" => "1" })
Rusp::HTTP.put(url, body: bytes, headers: { "Content-Type" => "image/png" })
Rusp::HTTP.patch(...); Rusp::HTTP.delete(url); Rusp::HTTP.head(url)
```

* HTTPS runs through Rusp's own TLS client (`lib/rusp/net/tls.rb`,
  `x509.rb`, `x25519.rb` in Ruby, `p256.rb` in C), which offers TLS 1.3
  and TLS 1.2 in one ClientHello and lets the server pick:
  * **TLS 1.3**: X25519, or P-256 after a HelloRetryRequest from a server
    without X25519 (FIPS-mode servers); TLS_AES_128_GCM_SHA256 /
    TLS_AES_256_GCM_SHA384.
  * **TLS 1.2**, for APIs and mail servers that have not moved on: only
    forward-secret ECDHE (X25519 or P-256) with AES-GCM:
    ECDHE-ECDSA and ECDHE-RSA with AES-128-GCM-SHA256 and
    AES-256-GCM-SHA384. The ServerKeyExchange signature (RSA PKCS #1 v1.5,
    RSA-PSS, ECDSA P-256/P-384) is checked under the certificate's key,
    whose type must match the suite, before the client sends its share;
    the extended master secret (RFC 7627) is used whenever the server
    supports it (`RUSP_TLS12_REQUIRE_EMS=1` refuses servers without it:
    the client never resumes or renegotiates, which is what the triple
    handshake attack needs, so it is accepted by default for old servers
    such as OpenSSL 1.0.2); records use RFC 5288's explicit nonce; the
    server's Finished is verified before any data is sent. Renegotiation
    is never done (an empty renegotiation_info is sent; a HelloRequest gets
    a no_renegotiation warning).
  * **Refused**: CBC suites, RSA key exchange, finite-field DHE,
    RC4/3DES/ChaCha20-only servers, TLS 1.1 and older, and a TLS 1.3
    server answering with TLS 1.2 or older while its random carries RFC
    8446's downgrade marker (a man in the middle stripping TLS 1.3).
  * Either way the server's chain is verified up to a root of the system
    trust store (`/etc/ssl/cert.pem` on macOS, the distribution's CA bundle
    on Linux; `SSL_CERT_FILE` names another), with validity dates, CA
    constraints, name constraints and the hostname (subjectAltName, IP
    addresses included) checked. The ephemeral private keys never touch
    the variable-time Bignum code used for public signature checks: X25519
    is constant-time Ruby, P-256 a constant-time C fragment (Montgomery
    field arithmetic, complete addition formulas, a masked fixed-window
    ladder; the peer's point is validated).
  * Not supported: client certificates, session resumption, revocation
    checks (OCSP/CRL).
  * Nothing to configure: TLS 1.2 is used only when the server does not
    speak TLS 1.3. `test/tls_feature_test.rb` runs it against local
    OpenSSL servers (1.3, 1.2-only with each suite, curve and signature
    scheme, a 1.2-only SMTP server; expired, wrong-host, untrusted and
    incomplete chains, CBC/RSA/DHE-only and TLS 1.1 servers, a downgrade
    and a tampered ServerKeyExchange are refused); the handshake parsers
    and P-256 are fuzzed under ASan+UBSan (`test/fuzz/parsers.rb tls p256`).
* Sockets are Rusp's own too: `Rusp::TCPClient` (`lib/rusp/net/tcp_client.rb`)
  on the PostgreSQL/MySQL clients' socket layer (`lib/rusp/net/socket.rb`:
  getaddrinfo, a non-blocking connect, poll(2) waits under the timeout).
* Redirects are followed (`redirects:`, default 5). 303 becomes a GET,
  and so do 301 and 302 after a POST. 307 and 308 keep the method. The
  Authorization and Cookie headers are dropped when a redirect goes to
  another host.
* Bodies may be chunked, have a Content-Length, or run until the server
  closes the connection. `timeout:` bounds connecting and each wait for
  data. Failures raise `Rusp::HTTP::Error`, and timeouts raise
  `Rusp::HTTP::TimeoutError`.
* The client blocks the calling process. From a web worker it holds up
  that worker's event loop, so call slow services from a job. It is opt-in
  to keep apps that do not call out small (the TLS stack and the trust
  store parser are about 0.3 MB of code; TLS 1.2 and P-256 added about
  80 KB of it: 6,162,944 -> 6,245,720 bytes for the test client of
  `test/tls_feature_test.rb`). The mailer's SMTP delivery uses the same
  client, so apps with a database (which compile the mailer) link it
  too; apps with neither pay nothing.

### Redis

`Rusp::Redis` (the `redis` integration, `lib/rusp/integrations/redis`) is a Redis client on the same
sockets and TLS client: RESP2/RESP3, AUTH and ACL users, `rediss://`,
pipelining, reconnects. It and its uses (the Redis cache store, cable
adapter, job queue and rate limiter) are described in
[app-services.md](app-services.md#redis-cache-broadcasts-jobs-and-rate-limits-across-servers).

## Not done (yet)

* **Streaming request bodies to disk as they arrive.** The event loop
  (`server.rb`) buffers a whole request, up to `RUSP_MAX_BODY_BYTES`,
  before the app sees it. Large uploads therefore cost that much memory
  per in-flight request. Only the multipart parser moves large parts to
  temp files.
* Multiple byte ranges in one request (`multipart/byteranges`). Rusp
  answers these with the whole body, which RFC 9110 allows.
* Analyzers (image dimensions, video previews).
* Variants are made synchronously in the worker that serves them.
