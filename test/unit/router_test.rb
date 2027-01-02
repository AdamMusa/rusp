# Rusp::Router: the DSL, static table, segment trie, params, helpers.

# A tool as `mount RouterTestTool => "/dashboard"` compiles (cli/modules.rb):
# its routes drawn where the mount line is.
module RouterTestTool
  #: (Rusp::Router, String) -> void
  def self.rusp_mount(r, at)
    r.get at, to: "tool#index"
    r.get at + "/:id", to: "tool#show"
  end
end

class RouterTest < Rusp::TestCase
  def router
    r = Rusp::Router.new
    r.draw do
      root "pages#home"
      get "/about", to: "pages#about", as: :about
      resources :posts do
        member { post :publish }
        collection { get :search }
        resources :comments, only: [:index, :create, :show]
      end
      resource :profile, only: [:show, :update]
      namespace :admin do
        resources :users, except: [:destroy]
      end
      scope "/v1" do
        get "/status", to: "status#show"
      end
      get "/files/*path", to: "files#show"
      get "/posts/:id/raw", to: "posts#raw"
      match "/either", to: "pages#either", via: [:get, :post]
      health_check "/up"
    end
    r
  end

  def find(r, verb, path)
    params = Rusp::Params.table
    route = r.recognize(verb, path, params)
    route.nil? ? nil : [route.controller_path + "#" + route.action, params]
  end

  def test_static_routes
    r = router
    assert_equal "pages#home", find(r, "GET", "/")[0]
    assert_equal "pages#about", find(r, "GET", "/about")[0]
    assert_equal "pages#about", find(r, "GET", "/about/")[0], "trailing slash"
    assert_equal "pages#about", find(r, "HEAD", "/about")[0], "HEAD falls back to GET"
    assert_nil find(r, "POST", "/about")
    assert_equal "status#show", find(r, "GET", "/v1/status")[0]
  end

  def test_resources
    r = router
    assert_equal "posts#index", find(r, "GET", "/posts")[0]
    assert_equal "posts#create", find(r, "POST", "/posts")[0]
    assert_equal "posts#new", find(r, "GET", "/posts/new")[0], "static beats :id"
    hit = find(r, "GET", "/posts/42")
    assert_equal "posts#show", hit[0]
    assert_equal "42", hit[1]["id"]
    assert_equal "posts#edit", find(r, "GET", "/posts/42/edit")[0]
    assert_equal "posts#update", find(r, "PATCH", "/posts/42")[0]
    assert_equal "posts#update", find(r, "PUT", "/posts/42")[0]
    assert_equal "posts#destroy", find(r, "DELETE", "/posts/42")[0]
    assert_equal "posts#raw", find(r, "GET", "/posts/42/raw")[0]
    assert_nil find(r, "GET", "/posts/42/nope")
  end

  def test_member_collection_and_nested
    r = router
    hit = find(r, "POST", "/posts/7/publish")
    assert_equal "posts#publish", hit[0]
    assert_equal "7", hit[1]["id"]
    assert_equal "posts#search", find(r, "GET", "/posts/search")[0]
    c = find(r, "GET", "/posts/7/comments/9")
    assert_equal "comments#show", c[0]
    assert_equal "7", c[1]["post_id"]
    assert_equal "9", c[1]["id"]
    assert_equal "comments#create", find(r, "POST", "/posts/7/comments")[0]
    assert_nil find(r, "DELETE", "/posts/7/comments/9"), "only:"
  end

  def test_singular_resource_and_namespace
    r = router
    assert_equal "profiles#show", find(r, "GET", "/profile")[0]
    assert_equal "profiles#update", find(r, "PATCH", "/profile")[0]
    assert_nil find(r, "DELETE", "/profile")
    assert_equal "admin/users#index", find(r, "GET", "/admin/users")[0]
    assert_equal "admin/users#show", find(r, "GET", "/admin/users/3")[0]
    assert_nil find(r, "DELETE", "/admin/users/3"), "except:"
  end

  def test_glob_and_percent_decoding
    r = router
    hit = find(r, "GET", "/files/a/b/c.txt")
    assert_equal "files#show", hit[0]
    assert_equal "a/b/c.txt", hit[1]["path"]
    p = find(r, "GET", "/posts/hello%20world")
    assert_equal "hello world", p[1]["id"]
    assert_nil find(r, "GET", "/posts//edit"), "an empty segment is not an :id"
  end

  def test_match_via_several_verbs
    r = router
    assert_equal "pages#either", find(r, "GET", "/either")[0]
    assert_equal "pages#either", find(r, "POST", "/either")[0]
    assert_nil find(r, "DELETE", "/either")
  end

  def test_health_route_is_built_in
    r = router
    assert_equal "rusp/health#show", find(r, "GET", "/up")[0]
    r2 = Rusp::Router.new
    r2.draw { get "/up", to: "mine#up" }
    assert_equal "mine#up", find(r2, "GET", "/up")[0], "an app's own /up wins"
  end

  # Rusp's own libraries draw their routes before the app's, and each draw
  # adds the implicit /up: the app's /up, drawn later, takes its place, so
  # the path is listed (and answered) once.
  def test_an_apps_health_route_after_an_earlier_draw_is_listed_once
    r = Rusp::Router.new
    r.draw { get "/rusp/thing", to: "rusp/thing#index" }
    r.draw do
      get "/up", to: "mine#up"
      get "/about", to: "pages#about"
    end
    ups = r.routes.select { |x| x.verb == "GET" && x.pattern == "/up" }
    assert_equal 1, ups.size, "GET /up once"
    assert_equal "mine#up", ups[0].controller_path + "#" + ups[0].action
    assert_equal "mine#up", find(r, "GET", "/up")[0]
    assert_equal "pages#about", find(r, "GET", "/about")[0], "the routes after it keep their places"
    assert_equal "rusp/thing#index", find(r, "GET", "/rusp/thing")[0]
    assert_equal 3, r.routes.size
  end

  def test_route_table_lists_every_route
    t = router.routes.map(&:to_s).join("\n")
    assert_match "GET     /posts/:id", t
    assert_match "posts#publish", t
  end

  def test_bad_target_fails_fast
    assert_raises(ArgumentError) { Rusp::Router.new.draw { get "/x", to: "nohash" } }
  end

  def test_named_route_helpers
    router
    assert_equal "/posts/5/edit", Rusp.fill_route(Rusp::NAMED_ROUTES["edit_post"].to_s, [5])
    assert_equal "/about", Rusp::NAMED_ROUTES["about"]
    assert_equal "/files/a%20b", Rusp.fill_route("/files/:name", ["a b"])
  end

  def test_inflections
    assert_equal "post", Rusp::Inflect.singularize("posts")
    assert_equal "category", Rusp::Inflect.singularize("categories")
    assert_equal "box", Rusp::Inflect.singularize("boxes")
    assert_equal "address", Rusp::Inflect.singularize("address")
    assert_equal "posts", Rusp::Inflect.pluralize("post")
    assert_equal "categories", Rusp::Inflect.pluralize("category")
    assert_equal "days", Rusp::Inflect.pluralize("day")
    assert_equal "boxes", Rusp::Inflect.pluralize("box")
    assert_equal "progresses", Rusp::Inflect.pluralize("progress")
    assert_equal "progress", Rusp::Inflect.singularize("progresses")
    assert_equal "news", Rusp::Inflect.pluralize("news")
    assert_equal "Admin::UserProfiles", Rusp::Inflect.camelize("admin/user_profiles")
  end

  # ---- constraints, concerns, redirects, shallow nesting, options ----------

  def router2
    r = Rusp::Router.new
    r.draw do
      root to: "home#index"
      get "/items/:id", to: "items#show", constraints: { id: /\d+/ }
      get "/items/:slug", to: "items#by_slug"
      constraints(year: /\d{4}/) do
        get "/archive/:year", to: "archive#year"
      end
      concern :commentable do
        resources :remarks, only: [:index, :create]
      end
      resources :articles, concerns: :commentable, param: :slug
      resources :photos, concerns: [:commentable], only: :index
      resources :boards do
        resources :cards, shallow: true do
          member { post :archive }
        end
      end
      resources :teams, shallow: true do
        resources :players do
          resources :goals, only: [:index, :show]
        end
      end
      namespace :ops do
        resources :jobs, only: [:show], constraints: { id: /[0-9a-f]+/ }
      end
      scope path: "/v2", module: "v2", as: "v2" do
        resources :widgets, only: [:index, :show], path: "gadgets", controller: "things"
      end
      get "/old", to: redirect("/new")
      get "/stories/:name", to: redirect("/articles/%{name}", status: 302), as: :story
      match "/anything", to: "pages#any", via: :all
    end
    r
  end

  def test_segment_constraints_fall_through
    r = router2
    hit = find(r, "GET", "/items/42")
    assert_equal "items#show", hit[0]
    assert_equal "42", hit[1]["id"]
    hit = find(r, "GET", "/items/blue-shoes")
    assert_equal "items#by_slug", hit[0], "the constraint failed: the next route with that shape"
    assert_equal "blue-shoes", hit[1]["slug"]
    assert_equal "items#show", find(r, "HEAD", "/items/7")[0]
    assert_equal "archive#year", find(r, "GET", "/archive/2026")[0]
    assert_nil find(r, "GET", "/archive/26"), "the whole segment must match"
    assert_nil find(r, "GET", "/archive/20261"), "anchored at both ends"
    assert_equal "ops/jobs#show", find(r, "GET", "/ops/jobs/beef")[0]
    assert_nil find(r, "GET", "/ops/jobs/xyz")
  end

  def test_concerns_param_and_only_symbol
    r = router2
    hit = find(r, "GET", "/articles/hello-world/remarks")
    assert_equal "remarks#index", hit[0]
    assert_equal "hello-world", hit[1]["article_id"]
    assert_equal "articles#show", find(r, "GET", "/articles/hello-world")[0]
    assert_equal "hello-world", find(r, "GET", "/articles/hello-world")[1]["slug"], "param: :slug"
    assert_equal "remarks#create", find(r, "POST", "/photos/3/remarks")[0]
    assert_equal "photos#index", find(r, "GET", "/photos")[0]
    assert_nil find(r, "GET", "/photos/3"), "only: :index (a Symbol)"
    assert_equal "/articles/:article_id/remarks", Rusp::NAMED_ROUTES["article_remarks"]
  end

  def test_shallow_nesting
    r = router2
    assert_equal "cards#index", find(r, "GET", "/boards/1/cards")[0]
    assert_equal "cards#new", find(r, "GET", "/boards/1/cards/new")[0]
    assert_equal "cards#create", find(r, "POST", "/boards/1/cards")[0]
    assert_equal "cards#show", find(r, "GET", "/cards/9")[0]
    assert_equal "cards#edit", find(r, "GET", "/cards/9/edit")[0]
    assert_equal "cards#destroy", find(r, "DELETE", "/cards/9")[0]
    assert_nil find(r, "GET", "/boards/1/cards/9"), "members leave the parent out"
    assert_equal "cards#archive", find(r, "POST", "/cards/9/archive")[0]
    assert_equal "/cards/:id", Rusp::NAMED_ROUTES["card"]
    assert_equal "/boards/:board_id/cards", Rusp::NAMED_ROUTES["board_cards"]
    # shallow: true on the parent applies to every level below it
    assert_equal "players#index", find(r, "GET", "/teams/1/players")[0]
    assert_equal "players#show", find(r, "GET", "/players/2")[0]
    assert_equal "goals#index", find(r, "GET", "/players/2/goals")[0]
    assert_equal "goals#show", find(r, "GET", "/goals/3")[0]
    assert_equal "teams#show", find(r, "GET", "/teams/1")[0]
  end

  # A path is named by its first route: a resource without index or show
  # still has its path helper (session_path for resource :session, only: [:new, :create]).
  def test_a_path_is_named_by_its_first_route
    r = Rusp::Router.new
    r.draw do
      resource :login, only: [:new, :create]
      resources :votes, only: [:create]
      resources :pings, only: [:update, :destroy]
    end
    assert_equal "logins#create", find(r, "POST", "/login")[0]
    assert_equal "/login", Rusp::NAMED_ROUTES["login"]
    assert_equal "/login/new", Rusp::NAMED_ROUTES["new_login"]
    assert_equal "/votes", Rusp::NAMED_ROUTES["votes"]
    assert_equal "/pings/:id", Rusp::NAMED_ROUTES["ping"]
  end

  # Routes declared in a resource's block are named as the old stack names
  # them: the action first on a record or a singular resource, nested
  # otherwise; `action:` picks the controller's action.
  def test_routes_in_a_resource_block_are_named
    r = Rusp::Router.new
    r.draw do
      scope "courses/:language/:course", as: :course do
        resource :workspace, only: [:show] do
          get :status
          delete :preview, action: :stop_preview, as: :stop_preview
        end
      end
      resources :photos do
        get :preview
        member { get :crop }
        collection { get :search }
      end
    end
    assert_equal "/courses/:language/:course/workspace/status", Rusp::NAMED_ROUTES["status_course_workspace"]
    assert_equal "/courses/:language/:course/workspace/preview", Rusp::NAMED_ROUTES["stop_preview_course_workspace"]
    assert_equal "workspaces#stop_preview", find(r, "DELETE", "/courses/ruby/x/workspace/preview")[0]
    assert_equal "/photos/:photo_id/preview", Rusp::NAMED_ROUTES["photo_preview"]
    assert_equal "/photos/:id/crop", Rusp::NAMED_ROUTES["crop_photo"]
    assert_equal "/photos/search", Rusp::NAMED_ROUTES["search_photos"]
  end

  def test_scope_options_and_helper_names
    r = router2
    assert_equal "v2/things#index", find(r, "GET", "/v2/gadgets")[0]
    assert_equal "v2/things#show", find(r, "GET", "/v2/gadgets/4")[0]
    assert_equal "/v2/gadgets", Rusp::NAMED_ROUTES["v2_widgets"]
    assert_equal "/v2/gadgets/:id", Rusp::NAMED_ROUTES["v2_widget"]
    assert_equal "home#index", find(r, "GET", "/")[0], "root to:"
    assert_equal "pages#any", find(r, "DELETE", "/anything")[0], "via: :all"
  end

  def test_redirect_routes
    r = router2
    hit = r.recognize("GET", "/old", Rusp::Params.table)
    assert_equal "rusp/redirect#show", hit.controller_path + "#" + hit.action
    assert_equal "/new", hit.redirect_to
    assert_equal 301, hit.redirect_status
    st = r.recognize("GET", "/stories/x", Rusp::Params.table)
    assert_equal 302, st.redirect_status
    assert_match "redirect(302) /articles/%{name}", st.to_s
  end

  # The same verb and path drawn twice: the first declared wins, mounted
  # tools included, so config/routes.rb's order decides.
  def test_the_first_declared_route_wins_mounts_included
    app_first = Rusp::Router.new
    app_first.draw do
      get "/dashboard", to: "dashboard#show"
      get "/dashboard/:id", to: "dashboard#item"
      RouterTestTool.rusp_mount(self, "/dashboard")
    end
    assert_equal "dashboard#show", find(app_first, "GET", "/dashboard")[0], "the app's route, above the mount"
    assert_equal "dashboard#item", find(app_first, "GET", "/dashboard/7")[0], "the app's dynamic route, above the mount"
    mount_first = Rusp::Router.new
    mount_first.draw do
      RouterTestTool.rusp_mount(self, "/dashboard")
      get "/dashboard", to: "dashboard#show"
      get "/dashboard/:id", to: "dashboard#item"
    end
    assert_equal "tool#index", find(mount_first, "GET", "/dashboard")[0], "the mount, above the app's route"
    assert_equal "tool#show", find(mount_first, "GET", "/dashboard/7")[0]
    assert_equal "tool#show", find(mount_first, "HEAD", "/dashboard/7")[0]
  end
end
