# The admin panel (Facet::Admin)

A back office for your models, built in: what Laravel Filament / Nova and
Rails ActiveAdmin / Avo give you, without a gem. Resource tables with
search, filters, scope tabs, sorting, pagination, bulk actions and CSV
export; show pages with associated records; create and edit forms with
validation errors, belongs_to selects and file uploads; custom actions; a
dashboard; a global search; and an audit log of every change. Pages are
server-rendered HTML with a small stylesheet and script (dark and light,
responsive, keyboard friendly).

The example app is [`examples/shop`](../examples/shop) (authentication,
policies, an enum, full-text search, attachments, optimistic locking); its
black-box suite is `test/admin_feature_test.rb`.

```
$ facet generate authentication            # optional: users and sign-in
$ facet generate admin                     # app/admin/<model>_admin.rb for every model, config/admin.rb
$ facet build && bin/app                   # then open http://localhost:3000/admin
```

## Resources

`facet generate admin` (or `facet generate admin Product` for one model)
writes one file per model, filled in from the schema and the model, for
you to edit:

```ruby
# app/admin/product_admin.rb
class ProductAdmin < Facet::Admin::Resource
  menu "Catalog"                          # sidebar group
  title_field :name                       # a record's name in links, selects, breadcrumbs
  columns :id, :name, :category, :price, :status, :featured, :stock, :review_count, :created_at
  search :name, :description              # full-text (FTS5) when the model is `searchable`, else LIKE
  filters :category, :status, :featured, :released_on, :created_at
  scopes :in_stock, :published, :draft    # model scopes / enum values, as tabs with counts
  form :name, :sku, :description, :category, :price, :stock, :status, :featured, :released_on, :image
  show :id, :name, :description           # default: every field
  export :id, :name, :sku, :category, :price, :status   # CSV columns (default: the show fields)
  readonly :sku                           # shown on the form, never written
  has_many :reviews                       # associated records on the show page (default: all)
  actions :index, :show, :new, :edit, :destroy, :export # the built-in actions to offer (default: all)
  sort :created_at, :desc
  per_page 10

  field :description, as: :textarea, help: "Shown on the product page", rows: 4
  field :price, label: "Price (USD)"
  field :kind, choices: %w[physical digital]            # a select of fixed values
  action :publish, label: "Publish", confirm: "Publish this product?"
  bulk_action :feature, label: "Feature"

  def publish(product)                    # a member action: answer a notice, or false
    return false if product.published?
    product.update(status: "published") && "Published #{product.name}."
  end

  def feature(products)                   # a bulk action gets the selected records
    products.each { |p| p.update(featured: true) }
    "Featured #{products.size} product(s)."
  end

  def review_count(product)               # a computed column: any method of the resource
    product.reviews.count
  end

  def authorize?(user, action, record)    # optional, on top of policies (below)
    action != "destroy" || user.admin?
  end
end
```

The resource for `Product` is `ProductAdmin` (or say `model Product`); it
lives at `/admin/products`. One resource per model.

### Fields and widgets

Every column, `belongs_to` association, attachment and (for
`Facet::SecurePassword` models) `password` is a field. Its type and
widget come from the schema; `field :x, as: :widget` changes the widget.

| From | Type | Widget (form) | Index / show | Filter |
|---|---|---|---|---|
| `string` | string | text (`email`, `url`, `color` from the name) | text, mailto / link | contains |
| `text` | text | textarea | truncated / paragraphs | contains |
| `integer`, `float` | integer, float | number | number | equals |
| `boolean` | boolean | toggle | inline switch (when editable) / Yes-No badge | Yes / No / Any |
| `date`, `datetime` | date, datetime | date, datetime-local | `<time>` | from / to |
| `enum :status, [...]` | enum | select of the labels | badge | select |
| `belongs_to :category` | belongs_to | select of the target's records, with a search box | link to the record | select |
| `has_one_attached :image` | attachment | file upload | thumbnail / link | |
| `has_many_attached :photos` | attachments | multiple file upload | thumbnails / links | |
| `include Facet::SecurePassword` | password | password (blank keeps the old one) | never shown | |
| a method of the resource | computed | read-only | its result | |

Widgets: `text textarea number toggle date datetime select belongs_to file
files email url password color hidden readonly`. Field options: `as:`,
`label:`, `help:`, `placeholder:`, `rows:`, `required:`, `choices:`.

Defaults, when the resource does not say: the title field is the first of
`name title label full_name display_name email subject username slug code
number` (else the first string column); the table shows `id`, the title
and up to five short columns plus `created_at`; the form has every
writable field; filters cover enums, booleans, belongs_to and dates;
scopes are the model's zero-argument scopes that filter (not those that
only order). Columns that look secret (`password`, `digest`, `token`,
`secret`, `otp`, `api_key` in the name) are left out of every default
list, and their values are never written to the audit log.
`created_at`, `updated_at`, `id`, polymorphic keys and counter caches
(`*_count`) are read-only. A `lock_version` column becomes a hidden form
field: a save over someone else's change answers 409 and says so.

### What a declaration may contain

The class body is read as text by `facet build` (see "How it works"). Each
declaration is one call, on one line or continued after a comma or an open
bracket, with literal arguments: symbols, strings, numbers, `true`/`false`,
`%w[...]` and `[...]` arrays. An unknown declaration or field name fails
the build with `file:line`. Methods (`def ...`) are yours: actions,
computed columns, `authorize?`.

## Pages

Mounted at `/admin` (`Facet::Admin.mount "/backoffice"` to move it):

| | |
|---|---|
| `GET /admin` | dashboard: a count per resource, metrics and lists, recent records, recent activity |
| `GET /admin/search?q=` | global search over every resource with `search` fields (5 hits each) |
| `GET /admin/:resource` | the table: `?q=` search, `?scope=`, `?f[field]=` filters (`f[date_from]`, `f[date_to]`), `?sort=&dir=`, `?page=`, `?per=` |
| `GET /admin/:resource/export` | CSV of the same query (all pages, up to 100,000 rows) |
| `GET /admin/:resource/lookup?q=` | JSON `[{"id","label"}]` for the belongs_to search boxes |
| `GET /admin/:resource/new`, `POST /admin/:resource` | create (`?product[category_id]=5` prefills) |
| `GET /admin/:resource/:id` | show, with has_many sections ("Add", "View all") and the record's history |
| `GET .../:id/edit`, `PATCH .../:id` | edit |
| `GET .../:id/delete`, `DELETE .../:id` | confirmation page, then delete (callbacks and `dependent:` rules run; a refusal such as `restrict_with_error` is shown) |
| `POST /admin/:resource/bulk` | `bulk_action=delete` or a `bulk_action` name, with `ids[5]=1&ids[7]=1` |
| `POST .../:id/actions/:name` | a member action |
| `PATCH .../:id/toggle/:field` | flip a boolean form field (the index's inline switch) |
| `GET /admin/audit`, `/admin/audit/:id` | the audit log, filterable by resource, action and user; one entry with before/after |

`facet routes` lists them. The slugs `audit`, `search` and `assets` are
reserved. An app route with the same path as an admin route wins.

Every page works without JavaScript. `/facet-admin.js` (about 4 KB) adds
the dark/light switch (remembered per browser), select-all, confirmation
dialogs, the belongs_to search boxes, and shortcuts: `/` focuses search,
`n` opens the new form on an index, `e` edits on a show page, `Esc`
leaves a field. The inline switches are `data-facet-stream` forms that
`facet.js` submits with `fetch`; the server answers a Turbo Stream that
replaces the cell (without JavaScript the same form redirects back).

### Dashboard widgets

```ruby
# config/admin.rb
Facet::Admin.metric("Published products") { Product.published.count }
Facet::Admin.list("Low stock") do
  Product.where("stock < ?", 5).order(:stock).limit(5).map { |p| ["#{p.name} (#{p.stock})", "/admin/products/#{p.id}"] }
end
```

A metric's block answers a value (shown with `to_s`); a list's block
answers `[text, path]` pairs (paths must be local). Both are escaped. A
widget that raises is logged and shows "error".

## Access

The panel refuses everyone until you say who may use it.

```ruby
# config/admin.rb (loaded after the models and controllers)
Facet::Admin.brand "Shop admin"
Facet::Admin.authorize { |request, user| !user.nil? && user.admin? }
Facet::Admin.http_basic "ops", ENV["ADMIN_PASSWORD"]   # optional; alone, or in front of authorize
```

* `user` is the controller's `current_user`: the one from
  `facet generate authentication`, or your own `current_user` in
  `ApplicationController`. The admin controller (generated as
  `FacetAdminController < ApplicationController`) inherits your
  before_actions and authentication.
* A signed-out visitor is redirected to `/sign_in` (when the app has it;
  `Facet::Admin.sign_in_path` otherwise) and comes back to the page they
  asked for. Without a sign-in page the answer is 401; a signed-in user
  the rule refuses gets 403. With neither a rule nor `http_basic` (or an
  empty password) every request gets 403 "Admin panel locked".
* `http_basic` alone guards the panel with HTTP Basic (401 with a
  challenge); with `authorize` too, both must pass.
* `facet generate admin` writes `config/admin.rb` with a rule that fits
  the app: `user.admin?` when `users` has an `admin` column, a list of
  emails in `FACET_ADMIN_EMAILS` when it has `email`, HTTP Basic with
  `FACET_ADMIN_PASSWORD` when there are no users.

**Per resource and per action.** When the model has a policy
(`app/policies/product_policy.rb`, see app-services.md), every action asks
it with Pundit's names: `index?` (index, export, lookup, search), `show?`,
`create?` (new, create), `update?` (edit, update, toggle), `destroy?`
(delete, bulk delete), and for a custom action its own `publish?` if the
policy has one, else `update?`. Collection-level checks get a new, unsaved
record. Then the resource's `authorize?(user, action, record)` must agree.
Links and buttons the user may not use are not shown, and the request is
refused (403) if sent anyway. Remember that `Facet::Policy` says no to
everything a policy does not define.

**Requests.** Every change is a POST/PATCH/DELETE with the session's CSRF
token (`protect_from_forgery` on the admin controller whatever the app
does). A form writes only the resource's `form` fields that are not
read-only: the generated `facet_admin_assign` has a `when` for those
columns and nothing else, so `product[id]`, `product[created_at]` or a
user's `password_digest` in a request are ignored. Every value is
HTML-escaped; CSV cells that a spreadsheet would run as a formula (`=`,
`+`, `-`, `@`) get a leading apostrophe. Pages carry
`<meta name="robots" content="noindex">`. Sort columns, filters and scopes
are looked up in the resource's own lists, never taken from the request.

## Audit log

Every create, update, toggle, delete (single or bulk) and custom action
writes a row to `facet_admin_audit` (a framework migration creates it):
who (`user_id`, `user_label`: the user's email, or the HTTP Basic name),
`action`, `resource`, `record_id`, `record_label`, `changes` (JSON,
`{"price": ["10.0", "12.0"]}`; for a delete, every visible field with its
last value), `ip` and `created_at`. Attachments appear as
`{"image": ["", "cover.png"]}`. Secret-looking fields are stored as
`[FILTERED]`. `/admin/audit` browses it; each record's show page lists its
own history. `Facet::Admin.audit false` turns it off. Custom actions record
what the action's last `save` changed (`previous_changes`).

## CLI

| | |
|---|---|
| `facet generate admin [Model]` | resources for every model except `Session` (or one model), and `config/admin.rb` if missing; existing files are left alone |
| `facet destroy admin Model` | removes `app/admin/<model>_admin.rb` |
| `facet build` | compiles `app/admin` (see below); unknown declarations and fields fail here |
| `facet routes` | includes the admin's routes |
| `facet doctor` | lists the resources, warns when no `authorize`/`http_basic` is configured or a resource names a missing model |

## How it works (Spinel)

Spinel compiles the whole program ahead of time; there is no `eval`,
`define_method` or `send` with a computed name at run time, and the admin
uses none of them (`test/admin_feature_test.rb` checks the sources).
`facet build` (`cli/admin.rb`) reads `app/admin/*.rb` as text, together
with the schema (`db/migrate`), the models (associations, enums,
attachments, `searchable`, presence validations, scopes) and
`app/policies`, and writes `build/admin.rb`:

```ruby
class Product                                   # per model: fields by name
  def facet_admin_text(__name)
    case __name
    when "id" then self.id.to_s
    when "name" then self.name.to_s
    when "status" then self.status.to_s          # the enum label
    ...
  def facet_admin_assign(__name, __value)       # only the writable form fields
    case __name
    when "name" then self.name = __value
    when "category_id" then self.category_id = __value
    ...
    else return false
  def facet_admin_attach(__name, __file) ...    # attachments
  def facet_admin_children(__name) ...          # has_many relations
  def facet_admin_policy(__user, __query)       # when ProductPolicy exists
    ProductPolicy.new(__user, self).facet_query(...)
end

class ProductAdmin                              # per resource: model and dispatch
  def facet_relation; Product.all; end
  def facet_scope(__rel, __name) ... when "in_stock" then __rel.in_stock ...
  def facet_member_action(__name, __rec) ... when "publish" then self.publish(__rec) ...
end

module Facet::Admin                             # the resources as data
  def self.facet_register_resources
    r = ProductAdmin.new
    r.setup("products", "Product", "products", "Products", "Product", "product")
    f = r.add_field("category", "Category", "belongs_to", "belongs_to", "category_id")
    f.target = "categories"
    r.columns = ["id", "name", ...]
    ...

class FacetAdminController < ApplicationController   # thin actions over Facet::Admin::Actions
  ...
Facet.routes do
  get Facet::Admin.path + "/:resource", to: "facet_admin#index"
  ...
```

At run time the class-body calls (`columns :id, ...`) are no-ops; the
library (`lib/facet/admin/admin.rb`, `admin_views.rb`, `admin_controller.rb`)
works only with that data and those methods, and with the public Record
API (relations, `where`/`reorder`/`limit`/`offset`/`count`, `search`,
`save`, `destroy`, `errors`, `changes`, `previous_changes`). Pages are
built as strings; forms use `Facet::FormBuilder`. The stylesheet and
script (`lib/facet/assets/admin.css`, `admin.js`) are embedded, with
`facet.js`, only in apps that have `app/admin`, and served fingerprinted
and immutable.

Measured on examples/shop (one worker, Apple M2, 40 sequential curl
requests per page on the same machine, which was busy with other builds:
load average about 55): the products index (10 rows with belongs_to
titles, a computed column, scope tab counts, filters and inline toggles)
is 18 KB of HTML, median 6.7 ms (fastest 1.9 ms); a search + filter +
sort of it the same; the dashboard 5 KB, 3.5 ms; show and edit pages
4-5 KB, about 2.4 ms; the global search 3 KB, 3.3 ms; a CSV export of 26
rows 4.4 ms. The stylesheet is 10 KB and the script 3.7 KB (plus
facet.js, 10 KB), fetched once and cached as immutable.

## Limits

* One resource per model; resources must be in `app/admin`, models in
  `app/models`.
* Declarations take literal arguments only (no lambdas, constants or
  computed lists); behaviour goes in methods.
* Search is FTS5 when every search field is in the model's `searchable`
  list, else `LIKE` (no index). Global search shows 5 hits per resource.
* belongs_to selects list 200 records (plus the current one); the search
  box fetches 20 matches as you type. Polymorphic belongs_to is shown
  read-only. has_many sections list 10 records; `through` and habtm
  associations have no "Add"/"View all" links.
* Nested forms (`accepts_nested_attributes_for`), has_many editing, image
  variants on the index, saved filters, charts and per-user column
  choices are not built. CSV export is capped at 100,000 rows and built
  in memory.
* Collection-level policy checks see a new record, not the model class.
* The audit log records what the panel did, not writes made elsewhere in
  the app; enum changes appear as stored integers (as `changes` reports
  them).
