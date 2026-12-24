# Routing

`config/routes.rb` is Rails' routing DSL. It runs once at boot; the
result is a Hash of static paths (one lookup per request) and a segment
trie for paths with `:param` and `*glob` segments. `facet routes` (or
`bin/<app> routes`) prints the table. A route pointing at a controller or
action that does not exist fails at boot, not at the first request.

```ruby
Facet.routes do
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
  cable "/cable"                                     # WebSockets (Action Cable protocol)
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

Nested resources get Rails' helper names, the parents' singular names
first: `post_comments_path(post)` (`/posts/:post_id/comments`),
`new_post_comment_path(post)`, `post_comment_path(post, comment)`. The
short names Facet used before (`comments_path`) still work when no other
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

A segment pattern must match the whole segment (as in Rails, it is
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
the match. Request-based constraints (subdomain, a lambda over the
request) are not supported: check them in a `before_action`.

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

`facet build` writes a method for every `*_path` / `*_url` name the app's
code uses (`posts_path`, `edit_post_path(@post)`, `post_comments_path(@post)`)
over the names the routes registered; a helper no route has raises
`NameError` naming the route. Records fill `:param` segments with
`to_param` (the id unless the model overrides it).

## Formats

`/posts/1.json` matches `/posts/:id` with `request.format == :json`, as
Rails' `(.:format)` does (see [http-and-files.md](http-and-files.md)).
