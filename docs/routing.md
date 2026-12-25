# Routing

`config/routes.rb` holds the routing DSL. It runs once at boot; the
result is a Hash of static paths (one lookup per request) and a segment
trie for paths with `:param` and `*glob` segments. `rusp routes` (or
`bin/<app> routes`) prints the table. A route pointing at a controller or
action that does not exist fails at boot, not at the first request.

```ruby
Rusp.routes do
  root "pages#home"                                  # or root to: "pages#home"
  get "/about", to: "pages#about", as: :about        # about_path
  match "/search", to: "search#index", via: [:get, :post]   # via: :all for every verb

  resources :posts do                                # index new create show edit update destroy
    member { post :publish }                         # POST /posts/:id/publish
    collection { get :drafts }                       # GET  /posts/drafts
    resources :comments, only: [:index, :create]     # /posts/:post_id/comments
  end
  resource :profile, only: [:show, :update]          # singular: /profile

  namespace :admin do                                # /admin/users -> Admin::UsersController, admin_users_path
    resources :users, except: :destroy
  end
  scope "/v1" do ... end                             # path only
  scope path: "/v2", module: "v2", as: "v2" do ... end   # path, controller module, helper prefix

  get "/files/*path", to: "files#show"               # params[:path] = "a/b/c.txt"
  cable "/cable"                                     # WebSockets (actioncable-v1-json subprotocol)
  health_check "/up"
end
```

## Resource options

```ruby
resources :photos, only: :index                      # a Symbol or an Array
resources :photos, path: "images"                    # /images, PhotosController, photos_path
resources :photos, controller: "images"              # /photos -> ImagesController
resources :articles, param: :slug                    # /articles/:slug (params[:slug])
resources :photos, as: "pictures"                    # pictures_path, picture_path
resources :posts, constraints: { id: /\d+/ }
```

## Nested resources and shallow nesting

Nested resources get helper names with the parents' singular names
first: `post_comments_path(post)` (`/posts/:post_id/comments`),
`new_post_comment_path(post)`, `post_comment_path(post, comment)`. The
short names Rusp used before (`comments_path`) still work when no other
route took them.

`shallow: true` (on the nested resource, or on the parent for every level
below it) keeps only the collection routes nested:

```ruby
resources :boards do
  resources :cards, shallow: true
end
# GET  /boards/:board_id/cards       cards#index   board_cards_path(board)
# GET  /boards/:board_id/cards/new   cards#new     new_board_card_path(board)
# POST /boards/:board_id/cards       cards#create
# GET  /cards/:id                    cards#show    card_path(card)
# GET  /cards/:id/edit               cards#edit    edit_card_path(card)
# PATCH/PUT/DELETE /cards/:id
```

## Constraints

A segment pattern must match the whole segment (it is
anchored at both ends). When it does not, the next route of the same shape
is tried:

```ruby
get "/items/:id", to: "items#show", constraints: { id: /\d+/ }
get "/items/:slug", to: "items#by_slug"              # /items/blue-shoes lands here

constraints(year: /\d{4}/) do                        # every route inside
  get "/archive/:year", to: "archive#year"
end
scope "/api", constraints: { id: /\d+/ } do ... end
```

A constraint costs nothing for routes that have none; for a route that
has one, the path is split and the pattern run only when that route is
the match.

Request constraints, with the same fall-through to the next
route of the same verb and path:

```ruby
constraints(subdomain: "admin") do                   # admin.example.com
  get "/", to: "admin/dashboard#show"
end
root "pages#home"                                    # every other host

get "/beta", to: "beta#show", constraints: ->(req) { req["x-beta"] == "1" }
get "/items/:id", to: "items#show", constraints: { subdomain: /\Aadm/, id: /\d+/ }
scope "/shop", constraints: { domain: "example.org" } do ... end

class StaffOnly < Rusp::RouteConstraint             # any object with matches?(request)
  def matches?(request) = request["x-staff-token"] == ENV["STAFF_TOKEN"]
end
constraints(StaffOnly.new) { get "/staff", to: "staff#index" }
```

`subdomain:`, `host:` and `domain:` take a String (equal) or a Regexp;
`request.subdomain` is everything left of the domain (`"a.b"` for a.b.example.com, `""` for
example.com, localhost or an IP; `RUSP_TLD_LENGTH=2` for
example.co.uk), `request.domain` too. A lambda gets the request. Objects
subclass `Rusp::RouteConstraint` (Spinel compiles calls to known
classes). The check runs only when the matched route has a request
constraint (one boolean test per request otherwise); `rusp routes`
lists the constraints.

### API versions in headers

```ruby
api_version 2 do                       # V2::PostsController
  resources :posts
end
api_version 1, default: true do        # V1::PostsController, and requests that name no version
  resources :posts
end
```

A request asks for a version with `X-API-Version: 2` (`header:` names
another), `Accept: application/vnd.myapp.v2+json` or `Accept:
application/json; version=2`, or `?api_version=2` (`param:`). Routes
of another version fall through to the next declaration of the same path;
a version no block declares is a 404. `module:` changes the controller
module (default `v2`), `path:` adds a path prefix, `as:` a helper
prefix.

## Concerns

```ruby
concern :commentable do
  resources :comments, only: [:index, :create]
end

resources :posts, concerns: :commentable             # /posts/:post_id/comments
resources :photos, concerns: [:commentable, :taggable]
resources :videos do
  concerns :commentable                              # inside a block
end
```

## Redirects

```ruby
get "/old", to: redirect("/new")                                    # 301
get "/stories/:name", to: redirect("/articles/%{name}", status: 302) # %{segment}: that parameter
get "/docs", to: redirect("https://docs.example.com")               # another host is allowed
```

## Named route helpers

`rusp build` writes a method for every `*_path` / `*_url` name the app's
code uses (`posts_path`, `edit_post_path(@post)`, `post_comments_path(@post)`)
over the names the routes registered; a helper no route has raises
`NameError` naming the route. Records fill `:param` segments with
`to_param` (the id unless the model overrides it).

## Formats

`/posts/1.json` matches `/posts/:id` with `request.format == :json`, as
if every route ended in an optional `(.:format)` (see [http-and-files.md](http-and-files.md)).
