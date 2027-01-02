# Black-box test of the admin panel (gem rusp_admin: gems/rusp_admin/*.rb, its cli.rb)
# through examples/shop, compiled by Spinel: the generator's output, the
# index (search, filters, scopes, sorting, pagination), forms (validation
# errors, belongs_to selects, file uploads, optimistic locking), delete,
# bulk and custom actions, CSV export, the inline Turbo Stream toggle,
# global search, authentication and authorization (sign-in redirect,
# non-admins, policies), CSRF, mass assignment, HTML escaping and the
# audit log.
#
#   ruby test/admin_feature_test.rb [examples/shop/bin/shop]
#
# Builds the app first when the binary is missing or older than its
# sources (RUSP_SKIP_BUILD=1 to never build).
require "minitest/autorun"
require_relative "support/engine"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "open3"
require "fileutils"
require "uri"
require "securerandom"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/shop")
BIN = File.expand_path(ARGV.shift || File.join(APP, "bin/shop"))
RUSP = File.join(ROOT, "bin/rusp")

def stale_binary?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.{rb,css,js}")) +
         [File.join(ROOT, "cli/rusp.rb")] + Dir.glob(File.join(ROOT, "gems/rusp_{admin,auth}/*.rb"))
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if RuspTestEngine.compile? && ENV["RUSP_SKIP_BUILD"] != "1" && stale_binary?
  unless File.exist?(RUSP)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed for examples/shop" unless system(RUSP, "build", chdir: APP, out: File::NULL)
end

PORT = (ENV["RUSP_TEST_PORT"] || (8560 + rand(30))).to_i
DIR = Dir.mktmpdir("rusp-admin")
LOG = File.join(DIR, "server.log")
ENV_VARS = { "DATABASE_PATH" => File.join(DIR, "shop.sqlite3"), "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "a" * 64,
             "RUSP_BCRYPT_COST" => "4", "RUSP_STORAGE_PATH" => File.join(DIR, "storage") }

out, st = Open3.capture2e(ENV_VARS, *RuspTestEngine.argv(APP, BIN), "db:seed", chdir: DIR)
abort "db:seed failed: #{out}" unless st.success?

MASTER = Process.spawn(ENV_VARS.merge("PORT" => PORT.to_s, "RUSP_WORKERS" => "2"), *RuspTestEngine.command(APP, BIN), out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end

# A cookie-keeping client.
class Browser
  attr_reader :last

  def initialize
    @cookies = {}
  end

  def get(path, headers = {})
    req(Net::HTTP::Get.new(path), headers)
  end

  def post(path, form, headers = {})
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    req(r, headers)
  end

  # multipart/form-data; files: { "field" => [filename, bytes, content_type] }
  def post_multipart(path, form, files = {})
    r = Net::HTTP::Post.new(path)
    parts = form.map { |k, v| [k, v] }
    files.each { |k, f| parts << [k, f[1], { filename: f[0], content_type: f[2] }] }
    r.set_form(parts, "multipart/form-data")
    req(r, {})
  end

  def req(r, headers)
    headers.each { |k, v| r[k] = v }
    r["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
    Array(res.get_fields("set-cookie")).each do |c|
      kv = c.split(";", 2)[0]
      k, v = kv.split("=", 2)
      if c =~ /max-age=0|expires=Thu, 01 Jan 1970/i
        @cookies.delete(k)
      else
        @cookies[k] = v
      end
    end
    @last = res
    res
  end

  def cookie_header
    @cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
  end

  # The CSRF token of the session (from the page's meta tag).
  def token(path = "/admin")
    get(path)
    t = @last.body[/name="csrf-token" content="([^"]+)"/, 1] || @last.body[/name="authenticity_token" value="([^"]+)"/, 1]
    raise "no CSRF token on #{path} (#{@last.code})" if t.nil?
    t
  end

  def sign_in(email, password = "password123")
    t = token("/sign_in")
    post("/sign_in", "authenticity_token" => t, "email" => email, "password" => password)
  end
end

ADMIN = Browser.new
r = ADMIN.sign_in("admin@example.com")
abort "admin sign in failed: #{r.code}" unless r.code == "302"
STAFF = Browser.new
r = STAFF.sign_in("staff@example.com")
abort "staff sign in failed: #{r.code}" unless r.code == "302"

class AdminFeatureTest < Minitest::Test
  def admin
    ADMIN
  end

  def text(html)
    html.gsub(/<[^>]+>/, " ").gsub(/\s+/, " ")
  end

  def create_product(name, extra = {})
    t = admin.token("/admin/products/new")
    form = { "authenticity_token" => t, "product[name]" => name, "product[price]" => "5", "product[category_id]" => "1",
             "product[status]" => "draft", "product[stock]" => "4" }.merge(extra)
    r = admin.post("/admin/products", form)
    assert_equal "303", r.code, "create #{name}: #{r.body[0, 500]}"
    r["location"][%r{/admin/products/(\d+)\z}, 1].to_i
  end

  def audit_for(resource, id)
    admin.get("/admin/audit?resource=#{resource}")
    admin.last.body
  end

  # ---- generator -------------------------------------------------------------------

  def test_generate_admin_writes_resources_from_the_schema
    Dir.mktmpdir("rusp-gen") do |d|
      %w[app/models app/controllers db/migrate config].each { |x| FileUtils.mkdir_p(File.join(d, x)) }
      FileUtils.cp_r(Dir.glob(File.join(APP, "app/models/*")), File.join(d, "app/models"))
      FileUtils.cp_r(Dir.glob(File.join(APP, "app/controllers/*")), File.join(d, "app/controllers"))
      FileUtils.cp_r(Dir.glob(File.join(APP, "db/migrate/*")), File.join(d, "db/migrate"))
      FileUtils.cp(File.join(APP, "config/routes.rb"), File.join(d, "config/routes.rb"))
      out, st = Open3.capture2e(RUSP, "generate", "admin", chdir: d)
      assert st.success?, out
      assert_match %r{create  app/admin/product_admin\.rb}, out
      refute File.exist?(File.join(d, "app/admin/session_admin.rb")), "sessions hold sign-in tokens: no resource by default"
      prod = File.read(File.join(d, "app/admin/product_admin.rb"))
      assert_includes prod, "class ProductAdmin < Rusp::Admin::Resource"
      assert_includes prod, "title_field :name"
      assert_match(/^  columns :id, :name, :category, :price, :status, :featured/, prod)
      assert_includes prod, "search :name, :description" # FTS columns (searchable)
      assert_match(/^  filters :category, :status, :featured, :released_on, :created_at$/, prod)
      assert_includes prod, "scopes :in_stock" # a filtering scope; `newest` only orders
      assert_match(/^  form :name, :description, :category, :price, :status, :featured, :released_on, :stock, :sku, :image$/, prod)
      refute_match(/form .*lock_version/, prod)
      user = File.read(File.join(d, "app/admin/user_admin.rb"))
      assert_match(/^  form :email, :admin, :password$/, user)
      refute_includes user, "password_digest"
      # who may use it: a controller of the app (config/initializers/admin.rb keeps the panel's settings)
      ctrl = File.read(File.join(d, "app/controllers/admin/application_controller.rb"))
      assert_includes ctrl, "class Admin::ApplicationController < Rusp::Admin::Controller"
      assert_includes ctrl, "def authorize_admin(user)\n    user.admin?\n  end"
      conf = File.read(File.join(d, "config/initializers/admin.rb"))
      assert_includes conf, "Rusp::Admin.brand"
      refute_includes conf, "Rusp::Admin.authorize"
      out, = Open3.capture2e(RUSP, "generate", "admin", "Product", chdir: d)
      assert_match(/identical  app\/admin\/product_admin\.rb/, out)
      out, st = Open3.capture2e(RUSP, "destroy", "admin", "Review", chdir: d)
      assert st.success?, out
      refute File.exist?(File.join(d, "app/admin/review_admin.rb"))
      # an unknown declaration fails the build with file:line
      File.write(File.join(d, "app/admin/category_admin.rb"), "class CategoryAdmin < Rusp::Admin::Resource\n  colums :id\nend\n")
      out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, RUSP, "build", chdir: d)
      refute st.success?
      assert_match %r{app/admin/category_admin\.rb:2: unknown admin declaration `colums`}, out
      File.write(File.join(d, "app/admin/category_admin.rb"), "class CategoryAdmin < Rusp::Admin::Resource\n  columns :id, :nope\nend\n")
      out, = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, RUSP, "build", chdir: d)
      assert_match(/Category has no field :nope/, out)
    end
  end

  def test_generated_code_is_plain_dispatch
    code = File.read(File.join(APP, "tmp/rusp/admin.rb"), encoding: "UTF-8")
    assigns = code.split("class Product\n", 2)[1].to_s[/def rusp_admin_assign.*?\n  end\n/m]
    refute_nil assigns
    %w[name sku description category_id price stock status featured released_on lock_version].each do |c|
      assert_includes assigns, "when #{c.dump} then self.#{c} = __value"
    end
    %w[id created_at updated_at].each { |c| refute_includes assigns, "when #{c.dump}" }
    user = code[/class User\n.*?\nend\n/m]
    refute_includes user, "password_digest = "
    assert_includes user, "when \"password\" then self.password = __value"
    assert_includes code, "def rusp_admin_policy(__user, __query)\n    ReviewPolicy.new(__user, self)"
    assert_includes code, "when \"publish\" then self.publish(__rec)"
    assert_includes code, "class RuspAdminController < ApplicationController"
    refute_match(/\bsend\(|define_method|const_get|instance_variable_[gs]et|method_missing/, code) # rusp:disable spinel/const-get spinel/define-method (a pattern asserting their absence)
  end

  def test_no_runtime_metaprogramming_in_the_admin
    files = Dir.glob(File.join(ROOT, "gems/rusp_admin/*.rb")) - [File.join(ROOT, "gems/rusp_admin/cli.rb")]
    assert_equal 5, files.size # admin, access (login, groups), controller, views, audit_migration (the db: tasks load it alone)
    files.each do |f|
      refute_match(/method_missing|send\(|public_send|const_get|define_method|instance_variable_[gs]et/, File.read(f, encoding: "UTF-8"), f) # rusp:disable spinel/const-get spinel/define-method (a pattern asserting their absence)
      refute_match(/\b(Thread|Mutex|Monitor|Queue)\b|Process\.pid/, File.read(f, encoding: "UTF-8"), f)
    end
  end

  # ---- access ------------------------------------------------------------------------

  def test_signed_out_visitors_are_sent_to_sign_in_and_back
    b = Browser.new
    r = b.get("/admin/products/export")
    assert_equal "302", r.code
    r = b.get("/admin/products?q=widget")
    assert_equal "302", r.code
    assert_equal "/sign_in", URI(r["location"]).path
    b.sign_in("admin@example.com")
    assert_equal "302", b.last.code
    assert_equal "/admin/products?q=widget", b.last["location"].sub(%r{\Ahttps?://[^/]+}, ""), "back where they were going"
  end

  def test_users_who_are_not_admins_get_403
    %w[/admin /admin/products /admin/products/1 /admin/audit /admin/products/export].each do |p|
      r = STAFF.get(p)
      assert_equal "403", r.code, p
      refute_includes r.body, "Widget", p
    end
    t = STAFF.token("/sign_in")
    r = STAFF.post("/admin/products/1", "_method" => "delete", "authenticity_token" => t)
    assert_equal "403", r.code
    assert admin.get("/admin/products/1").code == "200", "still there"
  end

  def test_mutations_need_the_csrf_token
    id = create_product("CSRF target #{SecureRandom.hex(2)}")
    r = admin.post("/admin/products/#{id}", "_method" => "delete")
    assert_equal "422", r.code
    r = admin.post("/admin/products/#{id}", "_method" => "delete", "authenticity_token" => "forged")
    assert_equal "422", r.code
    r = admin.post("/admin/products/bulk", "bulk_action" => "delete", "ids[#{id}]" => "1")
    assert_equal "422", r.code
    assert_equal "200", admin.get("/admin/products/#{id}").code
  end

  def test_policy_denies_deleting_reviews
    body = admin.get("/admin/reviews").body
    assert_includes body, "Ann"
    refute_includes body, "/delete\"", "no delete links where the policy says no"
    refute_match(/<option value="delete"/, body, "and no bulk delete")
    t = admin.token("/admin/reviews")
    r = admin.post("/admin/reviews/1", "_method" => "delete", "authenticity_token" => t)
    assert_equal "403", r.code
    assert_equal "403", admin.get("/admin/reviews/1/delete").code
    r = admin.post("/admin/reviews/bulk", "bulk_action" => "delete", "ids[1]" => "1", "authenticity_token" => t)
    assert_equal "403", r.code
    assert_equal "200", admin.get("/admin/reviews/1").code
    # the resource's own authorize?: no deleting yourself
    assert_equal "403", admin.get("/admin/users/1/delete").code
  end

  # ---- index -----------------------------------------------------------------------------

  def test_index_lists_sorts_and_paginates
    r = admin.get("/admin/products")
    assert_equal "200", r.code
    assert_equal "text/html; charset=utf-8", r["content-type"]
    body = r.body
    assert_match(/<h1>Products <span class="count">\d+<\/span>/, body)
    assert_equal 10, body.scan(/<tr id="row-products-\d+">/).size, "per_page 10"
    assert_includes body, "rel=\"next\""
    assert_match(%r{<a href="/admin/categories/\d+">(Books|Tools)</a>}, body, "belongs_to shows the target's title")
    r = admin.get("/admin/products?sort=price&dir=asc")
    prices = r.body.scan(%r{<td data-label="Price \(USD\)">([\d.]+)</td>}).flatten.map(&:to_f)
    assert_equal prices.sort, prices
    assert_includes r.body, "aria-sort=\"ascending\""
    r = admin.get("/admin/products?sort=price&dir=desc&page=2")
    p2 = r.body.scan(%r{<td data-label="Price \(USD\)">([\d.]+)</td>}).flatten.map(&:to_f)
    assert_equal p2.sort.reverse, p2
    assert_includes r.body, "<span aria-current=\"page\">2</span>"
    # junk sort columns and pages are ignored
    assert_equal "200", admin.get("/admin/products?sort=password_digest&dir=sideways&page=-4").code
    assert_equal "200", admin.get("/admin/products?sort=%22;drop%20table&page=999").code
  end

  def test_search_uses_full_text_search
    r = admin.get("/admin/products?q=espr")
    assert_includes r.body, "Espresso grinder"
    refute_includes r.body, "Widget 3<"
    r = admin.get("/admin/products?q=coffee")
    assert_includes r.body, "Espresso grinder", "matches the description too"
    r = admin.get("/admin/products?q=%22%20OR%20*")
    assert_equal "200", r.code, "FTS syntax in the query is quoted"
    r = admin.get("/admin/users?q=staff%25") # LIKE search escapes % and _
    refute_includes r.body, "staff@example.com"
    assert_includes admin.get("/admin/users?q=staff").body, "staff@example.com"
  end

  def test_filters_and_scopes
    body = admin.get("/admin/products?f[status]=published").body
    rows = text(body).scan(/\b(published|draft|archived)\b/).flatten
    assert rows.count("published") > 1
    refute_includes body, "<span class=\"badge\">draft</span>"
    body = admin.get("/admin/products?f[category]=1&per=100").body
    refute_includes body, "categories/2\">", "only category 1"
    body = admin.get("/admin/products?f[featured]=1").body
    refute_includes body, "aria-checked=\"false\""
    body = admin.get("/admin/products?f[released_on_from]=2026-03-01&f[released_on_to]=2026-03-31&per=100").body
    assert_equal 3, body.scan(/<tr id="row-products-\d+">/).size, "released in March: widgets 3, 12, 21"
    body = admin.get("/admin/products?scope=in_stock&per=100").body
    assert_includes body, "aria-current=\"page\">In stock"
    refute_includes body, "<td data-label=\"Stock\">0</td>"
    assert_match(/In stock <span class="count">\d+/, body)
    body = admin.get("/admin/reviews?f[rating]=5").body
    assert_includes body, "Ann"
    refute_includes body, ">Bob<"
  end

  # ---- forms -----------------------------------------------------------------------------

  def test_new_form_and_belongs_to_select
    body = admin.get("/admin/products/new").body
    assert_includes body, "enctype=\"multipart/form-data\""
    assert_match(/<select id="product_category_id" name="product\[category_id\]"[^>]*>.*<option value="1"[^>]*>Books<\/option>/m, body)
    assert_includes body, "data-lookup=\"/admin/categories/lookup\""
    assert_match(/<select id="product_status" name="product\[status\]".*<option value="draft"/m, body)
    assert_includes body, "<input type=\"file\" id=\"product_image\" name=\"product[image]\">"
    assert_includes body, "Shown on the product page"
    # prefilled from a has_many "Add" link
    body = admin.get("/admin/reviews/new?review%5Bproduct_id%5D=2").body
    assert_match(/<option value="2" selected>/, body)
    # the lookup behind the searchable select
    r = admin.get("/admin/products/lookup?q=espr")
    list = JSON.parse(r.body)
    assert_equal ["Espresso grinder"], list.map { |x| x["label"] }
  end

  def test_create_with_validation_errors
    t = admin.token("/admin/products/new")
    r = admin.post("/admin/products", "authenticity_token" => t, "product[name]" => "", "product[price]" => "-1",
                                      "product[category_id]" => "1")
    assert_equal "422", r.code
    assert_includes r.body, "2 errors prohibited this product from being saved"
    assert_includes r.body, "Name can&#39;t be blank"
    assert_includes r.body, "Price must be greater than or equal to 0"
    assert_includes r.body, "aria-invalid=\"true\""
    r = admin.post("/admin/products", "authenticity_token" => t, "product[name]" => "Enum", "product[price]" => "1",
                                      "product[category_id]" => "1", "product[status]" => "bogus")
    assert_equal "422", r.code
    assert_includes r.body, "Status: &#39;bogus&#39; is not a valid status"
  end

  def test_create_with_file_upload_and_mass_assignment_blocked
    t = admin.token("/admin/products/new")
    png = "\x89PNG\r\n\x1a\n".b + SecureRandom.random_bytes(64)
    name = "Upload #{SecureRandom.hex(3)}"
    r = admin.post_multipart("/admin/products",
                             { "authenticity_token" => t, "product[name]" => name, "product[price]" => "12.5",
                               "product[category_id]" => "2", "product[status]" => "published", "product[featured]" => "1",
                               "product[id]" => "9999", "product[created_at]" => "1999-01-01 00:00:00",
                               "product[lock_version]" => "42", "product[updated_at]" => "1999-01-01 00:00:00" },
                             { "product[image]" => ["cover.png", png, "image/png"] })
    assert_equal "303", r.code, r.body[0, 400]
    id = r["location"][%r{/admin/products/(\d+)\z}, 1].to_i
    refute_equal 9999, id
    body = admin.get("/admin/products/#{id}").body
    assert_includes body, name
    refute_includes body, "1999-01-01"
    url = body[%r{<img src="(/rusp/storage/[^"]+)"}, 1]
    refute_nil url, "the upload is attached and shown"
    img = admin.get(url)
    assert_equal "200", img.code
    assert_equal png, img.body.b
    edit = admin.get("/admin/products/#{id}/edit").body
    assert_includes edit, "name=\"product[lock_version]\" value=\"0\"", "lock_version from the form is ignored on create"
    # a user's password_digest is not assignable either
    ut = admin.token("/admin/users/new")
    email = "new#{SecureRandom.hex(3)}@example.com"
    r = admin.post("/admin/users", "authenticity_token" => ut, "user[email]" => email, "user[password]" => "password123",
                                   "user[password_digest]" => "x", "user[admin]" => "0")
    assert_equal "303", r.code, r.body[0, 400]
    b = Browser.new
    b.sign_in(email)
    assert_equal "302", b.last.code, "the password set through the form works"
    assert_equal "/", URI(b.last["location"]).path
  end

  def test_update_and_optimistic_locking
    id = create_product("Lockable #{SecureRandom.hex(2)}")
    t = admin.token("/admin/products/#{id}/edit")
    r = admin.post("/admin/products/#{id}", "_method" => "patch", "authenticity_token" => t, "product[price]" => "77.5",
                                            "product[lock_version]" => "0", "product[name]" => "Renamed #{id}")
    assert_equal "303", r.code
    body = admin.get("/admin/products/#{id}").body
    assert_includes body, "Renamed #{id}"
    assert_includes body, "77.5"
    r = admin.post("/admin/products/#{id}", "_method" => "patch", "authenticity_token" => t, "product[price]" => "1",
                                            "product[lock_version]" => "0")
    assert_equal "409", r.code
    assert_includes r.body, "Someone else changed this product"
    r = admin.post("/admin/products/#{id}", "_method" => "patch", "authenticity_token" => t, "product[name]" => "")
    assert_equal "422", r.code
    # a password left blank keeps the old one
    ut = admin.token("/admin/users/2/edit")
    r = admin.post("/admin/users/2", "_method" => "patch", "authenticity_token" => ut, "user[password]" => "", "user[email]" => "staff@example.com")
    assert_equal "303", r.code
  end

  def test_delete_with_confirmation_page
    id = create_product("Doomed #{SecureRandom.hex(2)}")
    body = admin.get("/admin/products/#{id}/delete").body
    assert_includes body, "This cannot be undone"
    t = body[/name="authenticity_token" value="([^"]+)"/, 1]
    r = admin.post("/admin/products/#{id}", "_method" => "delete", "authenticity_token" => t)
    assert_equal "303", r.code
    assert_equal "/admin/products", URI(r["location"]).path
    assert_equal "404", admin.get("/admin/products/#{id}").code
    # dependent: :restrict_with_error is reported, nothing deleted
    r = admin.post("/admin/categories/1", "_method" => "delete", "authenticity_token" => t)
    assert_equal "303", r.code
    assert_includes admin.get("/admin/categories/1").body, "Cannot delete record because dependent products exist"
  end

  def test_bulk_delete_and_bulk_action
    a = create_product("Bulk A #{SecureRandom.hex(2)}")
    b = create_product("Bulk B #{SecureRandom.hex(2)}")
    c = create_product("Bulk C #{SecureRandom.hex(2)}")
    t = admin.token("/admin/products")
    r = admin.post("/admin/products/bulk", "authenticity_token" => t, "bulk_action" => "feature", "ids[#{a}]" => "1", "ids[#{b}]" => "1")
    assert_equal "303", r.code
    assert_includes admin.get("/admin/products").body, "Featured 2 product(s)."
    assert_includes admin.get("/admin/products/#{a}").body, "badge yes"
    r = admin.post("/admin/products/bulk", "authenticity_token" => t, "bulk_action" => "delete", "ids[#{a}]" => "1", "ids[#{c}]" => "1")
    assert_equal "303", r.code
    assert_includes admin.get("/admin/products").body, "Deleted 2 products."
    assert_equal "404", admin.get("/admin/products/#{a}").code
    assert_equal "404", admin.get("/admin/products/#{c}").code
    assert_equal "200", admin.get("/admin/products/#{b}").code
    r = admin.post("/admin/products/bulk", "authenticity_token" => t, "bulk_action" => "nope", "ids[#{b}]" => "1")
    assert_equal "404", r.code
  end

  def test_member_action
    id = create_product("Actionable #{SecureRandom.hex(2)}")
    body = admin.get("/admin/products/#{id}").body
    assert_includes body, "data-confirm=\"Publish this product?\""
    t = admin.token("/admin/products/#{id}")
    r = admin.post("/admin/products/#{id}/actions/publish", "authenticity_token" => t)
    assert_equal "303", r.code
    body = admin.get("/admin/products/#{id}").body
    assert_includes body, "Published Actionable"
    assert_includes body, "<span class=\"badge\">published</span>"
    admin.post("/admin/products/#{id}/actions/publish", "authenticity_token" => t)
    assert_includes admin.get("/admin/products/#{id}").body, "Publish failed.", "an action answering false"
    assert_equal "404", admin.post("/admin/products/#{id}/actions/destroy_all", "authenticity_token" => t).code
  end

  def test_inline_toggle_answers_a_turbo_stream
    id = create_product("Toggle #{SecureRandom.hex(2)}")
    t = admin.token("/admin/products")
    r = admin.post("/admin/products/#{id}/toggle/featured", { "_method" => "patch", "authenticity_token" => t },
                   "Accept" => "text/vnd.turbo-stream.html, text/html")
    assert_equal "200", r.code
    assert_match(%r{\Atext/vnd\.turbo-stream\.html}, r["content-type"])
    assert_includes r.body, "<turbo-stream action=\"replace\" target=\"cell-tg-products-#{id}-featured\">"
    assert_includes r.body, "aria-checked=\"true\""
    r = admin.post("/admin/products/#{id}/toggle/featured", "_method" => "patch", "authenticity_token" => t)
    assert_equal "303", r.code, "without JavaScript: a redirect"
    assert_includes admin.get("/admin/products/#{id}").body, "badge no"
    assert_equal "404", admin.post("/admin/products/#{id}/toggle/name", "_method" => "patch", "authenticity_token" => t).code
  end

  # ---- show, export, search, dashboard ------------------------------------------------------------

  def test_show_lists_has_many_records
    body = admin.get("/admin/products/1").body
    assert_includes body, "<h2>Reviews <span class=\"count\">2</span></h2>"
    assert_includes body, "/admin/reviews/new?review%5Bproduct_id%5D=1"
    assert_match(%r{<a href="/admin/reviews/\d+">Ann</a>}, body)
    body = admin.get("/admin/categories/1").body
    assert_match(/<h2>Products <span class="count">\d+<\/span>/, body)
    assert_includes body, "View all"
    assert_equal "404", admin.get("/admin/products/999999").code
    assert_equal "404", admin.get("/admin/nothing").code
  end

  def test_csv_export
    evil = create_product("=HYPERLINK(\"http://evil\")")
    r = admin.get("/admin/products/export?f[category]=1&sort=id&dir=asc")
    assert_equal "200", r.code
    assert_match(%r{\Atext/csv}, r["content-type"])
    assert_match(/attachment; filename="products-\d+-\d+\.csv"/, r["content-disposition"])
    lines = r.body.split("\r\n")
    assert_equal "ID,Name,Sku,Category,Price (USD),Status,Stock,Review count", lines[0]
    assert(lines[1..].all? { |l| l.include?(",Books,") }, "filtered, belongs_to as its title")
    row = lines.find { |l| l.start_with?("#{evil},") }
    assert_includes row, "\"'=HYPERLINK(\"\"http://evil\"\")\"", "formula cells are neutralized and quoted"
    w1 = lines.find { |l| l.include?(",Widget 1,") }
    assert_match(/,2\z/, w1, "computed column (review count)")
  end

  def test_global_search_and_dashboard
    body = admin.get("/admin/search?q=espr").body
    assert_match(%r{<a href="/admin/products/\d+">Espresso grinder</a>}, body)
    body = admin.get("/admin/search?q=Ann").body
    assert_match(%r{<a href="/admin/reviews/\d+">Ann</a>}, body)
    body = admin.get("/admin").body
    assert_match(%r{<span class="lbl">Products</span><svg[^>]*>.*?</svg></span><span class="num">\d+</span>}, body)
    assert_match(%r{<span class="lbl">Published products</span><svg[^>]*>.*?</svg></span><span class="num">\d+</span>}, body, "metric widget")
    assert_includes body, "<h2>Low stock</h2>"
    assert_includes body, "Recent products"
  end

  def test_everything_is_escaped
    id = create_product("<script>alert(1)</script>", "product[description]" => "<img src=x onerror=alert(2)>")
    [admin.get("/admin/products/#{id}").body, admin.get("/admin/products?q=alert").body, admin.get("/admin/products/#{id}/edit").body,
     admin.get("/admin").body].each do |body|
      refute_includes body, "<script>alert"
      refute_includes body, "<img src=x"
    end
    assert_includes admin.get("/admin/products/#{id}").body, "&lt;script&gt;alert(1)&lt;/script&gt;"
    r = admin.get("/admin/products?q=%3Cscript%3E&f[status]=%22%3E%3Cb%3E")
    refute_includes r.body, "\"><b>"
  end

  # ---- audit -----------------------------------------------------------------------------------

  def test_audit_log_records_who_changed_what
    name = "Audited #{SecureRandom.hex(2)}"
    id = create_product(name, "product[price]" => "10")
    t = admin.token("/admin/products/#{id}/edit")
    admin.post("/admin/products/#{id}", "_method" => "patch", "authenticity_token" => t, "product[price]" => "12",
                                        "product[lock_version]" => "0")
    admin.post("/admin/products/#{id}", "_method" => "delete", "authenticity_token" => t)
    body = admin.get("/admin/audit?resource=products").body
    assert_includes body, "<h1>Audit log"
    rows = body.scan(%r{<tr><td data-label="When"><a href="/admin/audit/(\d+)">.*?</tr>}m)
    refute_empty rows
    mine = body.scan(%r{<tr><td data-label="When"><a href="/admin/audit/(\d+)">(?:(?!</tr>).)*?Product #{Regexp.escape(name)}(?:(?!</tr>).)*?</tr>}m).flatten
    assert_equal 3, mine.size, "create, update, destroy"
    actions = mine.map { |aid| admin.get("/admin/audit/#{aid}").body[%r{<dt>Action</dt><dd>(\w+)</dd>}, 1] }
    assert_equal %w[destroy update create], actions
    upd = admin.get("/admin/audit/#{mine[1]}").body
    assert_includes upd, "<dt>Who</dt><dd>admin@example.com (id 1)</dd>"
    assert_match(%r{<th scope="row">price</th><td><del>10.0</del></td><td><ins>12.0</ins></td>}, upd)
    del = admin.get("/admin/audit/#{mine[0]}").body
    assert_match(%r{<th scope="row">name</th><td><del>#{Regexp.escape(name)}</del></td>}, del, "what the delete removed")
    body = admin.get("/admin/audit?event=destroy&user=admin").body
    refute_includes body, "<span class=\"badge\">create</span>"
    # secrets never reach the log
    ut = admin.token("/admin/users/2/edit")
    admin.post("/admin/users/2", "_method" => "patch", "authenticity_token" => ut, "user[password]" => "another-password-1")
    entry = admin.get("/admin/audit?resource=users").body[%r{/admin/audit/(\d+)}, 1]
    detail = admin.get("/admin/audit/#{entry}").body
    assert_includes detail, "[FILTERED]"
    refute_match(/\$2a\$/, detail)
  end

  # The shop defines no jobs of its own (only the framework's mail
  # delivery job is linked), so its job runner starts on the first
  # enqueue, not with the workers; the queued job still runs, a crashed
  # runner is restarted, and jobs found queued at boot start it at once.
  def test_job_runner_starts_on_the_first_enqueue
    port = PORT + 2
    dir = Dir.mktmpdir("rusp-lazy-jobs")
    env = ENV_VARS.merge("DATABASE_PATH" => File.join(dir, "shop.sqlite3"), "RUSP_STORAGE_PATH" => File.join(dir, "storage"),
                         "RUSP_MAIL_DELIVERY" => "file", "PORT" => port.to_s, "RUSP_WORKERS" => "2")
    out, st = Open3.capture2e(env, *RuspTestEngine.argv(APP, BIN), "db:seed", chdir: dir)
    assert st.success?, out
    log = File.join(dir, "server.log")
    boot = lambda do
      File.write(log, "")
      pid = Process.spawn(env, *RuspTestEngine.command(APP, BIN), out: log, err: log, chdir: dir)
      Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
        sleep 0.05 until File.read(log).include?("worker 1 booted")
      end
      pid
    end
    stop = lambda do |pid|
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
    master = boot.call
    begin
      sleep 0.5
      refute_match(/job runner booted/, File.read(log), "no runner before anything is queued")
      assert_equal 2, `pgrep -P #{master}`.split.size, "two workers, no job runner"
      http = Net::HTTP.new("127.0.0.1", port)
      r = http.get("/passwords/new")
      cookie = Array(r.get_fields("set-cookie")).map { |c| c.split(";", 2)[0] }.join("; ")
      tok = r.body[/name="csrf-token" content="([^"]+)"/, 1]
      req = Net::HTTP::Post.new("/passwords")
      req["Cookie"] = cookie
      req.set_form_data("authenticity_token" => tok, "email" => "admin@example.com")
      assert_equal "302", http.request(req).code
      mails = File.join(dir, "tmp/mails/*.eml")
      Timeout.timeout(10) { sleep 0.05 until File.read(log).include?("job runner booted") && !Dir.glob(mails).empty? }
      assert_includes File.read(Dir.glob(mails).first), "admin@example.com", "the queued mail was delivered"
      runner = File.read(log)[/job runner booted \(pid (\d+)\)/, 1].to_i
      Process.kill("KILL", runner)
      Timeout.timeout(10) { sleep 0.05 until File.read(log).scan(/job runner booted/).size >= 2 }
    ensure
      stop.call(master)
    end
    sqlite = ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3"].find { |f| File.executable?(f) }
    return if sqlite.nil? # (the test tool only; the app links its own SQLite)
    later = Time.now.to_i + 3600
    sql = "INSERT INTO rusp_jobs (class_name, args, run_at, created_at, queue, priority) " \
          "VALUES ('Rusp::MailDeliveryJob', '{}', #{later}, #{later - 3600}, 'default', 0)"
    assert system(sqlite, File.join(dir, "shop.sqlite3"), sql)
    master = boot.call
    begin
      Timeout.timeout(10) { sleep 0.05 until File.read(log).include?("job runner booted") }
    ensure
      stop.call(master)
    end
  end

  def test_http_basic_in_front_of_the_panel
    port = PORT + 1
    pid = Process.spawn(ENV_VARS.merge("PORT" => port.to_s, "RUSP_WORKERS" => "0", "SHOP_ADMIN_PASSWORD" => "s3cret"),
                        *RuspTestEngine.command(APP, BIN), out: File::NULL, err: File::NULL, chdir: DIR)
    begin
      Timeout.timeout(RuspTestEngine.boot_timeout(10)) do
        begin
          TCPSocket.new("127.0.0.1", port).close
        rescue Errno::ECONNREFUSED
          sleep 0.05
          retry
        end
      end
      get = lambda do |user, pass, cookie|
        r = Net::HTTP::Get.new("/admin/products")
        r.basic_auth(user, pass) if user
        r["Cookie"] = cookie if cookie
        Net::HTTP.start("127.0.0.1", port) { |h| h.request(r) }
      end
      r = get.call(nil, nil, nil)
      assert_equal "401", r.code
      assert_equal "Basic realm=\"Admin\"", r["www-authenticate"]
      assert_equal "401", get.call("ops", "wrong", nil).code
      r = get.call("ops", "s3cret", nil)
      assert_equal "401", r.code, "the authorize rule still wants an admin user"
      assert_includes r.body, "Sign in to use the admin panel."
      cookie = ADMIN.cookie_header
      assert_equal "200", get.call("ops", "s3cret", cookie).code
    ensure
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  # ---- assets and page weight ----------------------------------------------------------------------

  def test_assets_and_page_weight
    body = admin.get("/admin/products").body
    # the tools' one stylesheet and script (admin, job monitor, inbox, dashboard)
    css = body[%r{href="(/rusp-tools-[0-9a-f]{16}\.css)"}, 1]
    js = body[%r{src="(/rusp-tools-[0-9a-f]{16}\.js)"}, 1]
    refute_nil css
    refute_nil js
    r = admin.get(css)
    assert_equal "200", r.code
    assert_equal "public, max-age=31536000, immutable", r["cache-control"]
    # (it replaces the admin's 10 KB sheet and the dashboard's 5.5 KB, and styles the inbox and job monitor too)
    assert_operator r.body.bytesize, :<, 24_000
    assert_operator admin.get(js).body.bytesize, :<, 8_000
    assert_operator body.bytesize, :<, 40_000, "an index page of 10 rows"
    assert_includes body, "<meta name=\"robots\" content=\"noindex\">"
    assert_includes body, "<a class=\"skip\" href=\"#main\">"
  end
end
