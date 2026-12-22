# Facet::Router: the DSL, static table, segment trie, params, helpers.
class RouterTest < Facet::TestCase
  def router
    r = Facet::Router.new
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
    params = Facet::Params.table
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
    assert_equal "facet/health#show", find(r, "GET", "/up")[0]
    r2 = Facet::Router.new
    r2.draw { get "/up", to: "mine#up" }
    assert_equal "mine#up", find(r2, "GET", "/up")[0], "an app's own /up wins"
  end

  def test_route_table_lists_every_route
    t = router.routes.map(&:to_s).join("\n")
    assert_match "GET     /posts/:id", t
    assert_match "posts#publish", t
  end

  def test_bad_target_fails_fast
    assert_raises(ArgumentError) { Facet::Router.new.draw { get "/x", to: "nohash" } }
  end

  def test_named_route_helpers
    router
    assert_equal "/posts/5/edit", Facet.fill_route(Facet::NAMED_ROUTES["edit_post"].to_s, [5])
    assert_equal "/about", Facet::NAMED_ROUTES["about"]
    assert_equal "/files/a%20b", Facet.fill_route("/files/:name", ["a b"])
  end

  def test_inflections
    assert_equal "post", Facet::Inflect.singularize("posts")
    assert_equal "category", Facet::Inflect.singularize("categories")
    assert_equal "box", Facet::Inflect.singularize("boxes")
    assert_equal "address", Facet::Inflect.singularize("address")
    assert_equal "posts", Facet::Inflect.pluralize("post")
    assert_equal "categories", Facet::Inflect.pluralize("category")
    assert_equal "days", Facet::Inflect.pluralize("day")
    assert_equal "boxes", Facet::Inflect.pluralize("box")
    assert_equal "Admin::UserProfiles", Facet::Inflect.camelize("admin/user_profiles")
  end
end
