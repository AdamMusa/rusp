# API mode

A Rusp app can be the JSON backend of a separate frontend (React, Vue,
Svelte, a mobile app). `rusp new NAME --api` starts one:
no views, JSON errors, CORS, token authentication, WebSockets and the
built SPA served from `public/` with client-side-routing fallback.
`examples/chat` is one; `test/api_cable_test.rb` drives it.

```
$ rusp new chat --api && cd chat
$ rusp generate api Message room:string body:text user:references
```

`rusp generate api` writes the model, its migration, an `Api::` JSON
controller (index/show/create/update/destroy with strong parameters, 422
with `{"errors": {...}}`) and the routes inside `namespace :api`.

## CORS

```ruby
# config/application.rb
Rusp.cors origins: ["http://localhost:5173"], credentials: true
Rusp.cors origins: "*", methods: %w[GET POST], headers: %w[Content-Type Authorization], max_age: 600, expose: %w[X-Total]
```

Preflights (`OPTIONS` with `Access-Control-Request-Method`) are answered
before routing; responses to allowed origins carry
`Access-Control-Allow-Origin` (the origin itself when credentials are
allowed), `Vary: Origin` and the exposed headers. Requests without an
`Origin` header pass straight through.

## Token authentication (personal access tokens)

```ruby
class User < ApplicationRecord
  include Rusp::HasApiTokens
end

token = user.create_token("cli", abilities: ["posts:read"], expires_in: 30 * 86_400)
token.plain_text_token            # "<id>|<secret>": give it to the client, once

class Api::PostsController < ApplicationController
  before_action :authenticate_token!            # 401 without a valid Bearer token
  def index
    head :forbidden unless token_can?("posts:read")
    render json: Post.where(user_id: token_owner.id).as_json
  end
end
```

Only the SHA-256 digest of a token is stored (`api_tokens`, a framework
migration); comparison is constant-time; `last_used_at` is kept.

## Versioning

By path (`namespace :v1`, `scope "/v2", module: "v2"`) or by header:

```ruby
api_version 2 do resources :posts end               # X-API-Version: 2, Accept: ...vnd.app.v2+json, ?api_version=2
api_version 1, default: true do resources :posts end
```

See [http-and-files.md](http-and-files.md#routing).

## Rate limiting

```ruby
class Api::PostsController < ApplicationController
  rate_limit to: 60, within: 60                  # per client IP and route
  rate_limit to: 5, within: 600, only: [:create]
end

class SessionsController < ApplicationController
  rate_limit to: 10, within: 3.minutes, only: :create, with: -> { redirect_to new_session_path, alert: "Try again later." }
end
```

Counted in shared memory by every worker, so the limit holds across the
whole server. Over it: `429` with `Retry-After` and `X-RateLimit-Limit`,
or what `with:` does (a lambda on one line, as Rails takes it: `rusp build`
makes it a method of the controller). `by:`, `store:` and `name:` are
accepted; the count is per client IP and route.

## JSON errors

`Rusp.api_only!` makes every framework error (404, 422 CSRF, 500, ...) a
JSON body `{"error": "...", "status": 404}`; without it, requests that ask
for JSON (Accept, a JSON body, or a path under `/api/`) get JSON errors and
the others plain text.

## Resources (serializers)

```ruby
# app/resources/post_resource.rb
class PostResource < Rusp::Resource
  attributes :id, :title, :published_at
  attribute(:author) { |post| AuthorResource.new(post.author) }
  attribute(:comments) { |post| CommentResource.collection(post.comments) }
  attribute :body, if: ->(post) { post.published? }        # left out unless true
end

class AdminPostResource < PostResource                     # the parent's fields, then these
  attributes :created_at, :updated_at
end

render json: PostResource.new(@post)                        # {"id":1,"title":"...",...}
render json: PostResource.new(@post, wrap: "post")          # {"post":{...}}
render json: PostResource.collection(@posts)                # [{...}, {...}]
render json: PostResource.collection(page, meta: page.pagination)   # {"data":[...],"meta":{"current_page":1,...}}
```

API resources: the JSON shape of a model, defined apart from the
model. Plain attributes are read with `read_attribute` (columns,
`attribute`s, enums as stored); a block gets the record and returns any
JSON value, another resource or a collection. `app/resources/` is loaded
by `rusp build`; the blocks are kept as procs, so nothing is looked up
by name.

## OpenAPI documents

```ruby
# config/application.rb
Rusp.openapi title: "Chat API", version: "1.2.0"                       # GET /openapi.json
Rusp.openapi title: "Shop", path: "/api/docs.json", prefix: "/api/v1", description: "..."
```

```
$ rusp openapi > openapi.json            # or bin/<app> openapi on a server
```

An OpenAPI 3.1 document of the API, made from what the app already
declares, with no annotations to write:

* **paths** from the route table: the routes under `prefix:` (default
  `/api` when the app has such routes, else every route but the
  framework's own); `:id` segments become path parameters (integers for
  `id` and `*_id`); resources' `new`/`edit` are left out when the
  controller has no such action;
* **request bodies** of `create` and `update` from the controller's strong
  parameters (`params.require(:post).permit(:title, :body)`), each field
  typed by the model's column;
* **responses** by action: `index` an array of the model, `show`/`update`
  the model (404, and 422 with the errors object for `update`), `create`
  201 with the model or 422, `destroy` 204; other actions a plain 200 (201
  for POST);
* **components.schemas** from the models' columns, as `rusp build` reads
  them from the migrations (digests, passwords, secrets and `*_token`
  columns are left out);
* **security**: `bearerAuth` on actions behind
  `before_action :authenticate_token!` (its `only:`/`except:` respected).

The model of a controller is the singular of its name
(`Api::ProjectsController` -> `Project`). Feed the document to Swagger UI,
Redoc, or a client generator. `test/platform_feature_test.rb` checks the
document of `examples/platform`.

## WebSockets and the SPA

`cable "/cable"` in the routes speaks the actioncable-v1-json subprotocol
(any client of that subprotocol connects unchanged); `spa_fallback "index.html"`
serves the frontend's entry file for unknown GET paths that do not ask for
JSON. See the README and [views-and-frontend.md](views-and-frontend.md).
