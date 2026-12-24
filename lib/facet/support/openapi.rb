# OpenAPI 3.1 documents for API apps (rswag, Laravel Scramble, OpenApiSpex):
#
#   # config/app.rb
#   Facet.openapi title: "Chat API", version: "1.2.0"     # GET /openapi.json
#   Facet.openapi title: "Shop", path: "/api/docs.json", prefix: "/api/v1", description: "..."
#
#   $ facet openapi > openapi.json        # or bin/<app> openapi
#
# The document is put together at boot from what the app already says:
#
#   * paths and operations from the route table (`prefix:` keeps only the
#     routes under it; default "/api" when there are any, else every route
#     but the framework's own), path parameters from `:segments`;
#   * request bodies from the controller's strong parameters
#     (`params.require(:post).permit(:title, :body)`), typed by the model's
#     columns;
#   * responses from the resource: index -> an array of the model, show /
#     create / update -> the model (422 with errors for create/update),
#     destroy -> 204; `components.schemas` from the models' columns
#     (`facet build` reads the migrations, see FacetCLI.compile_openapi);
#   * bearer-token security for controllers that call authenticate_token!.
#
# `facet build` writes the per-action facts (build/openapi.rb) as
# registrations of JSON fragments; nothing is inspected at run time.
module Facet
  class OpenAPIConfig
    attr_accessor :title, :version, :path, :prefix, :description

    def initialize
      @title = "API"
      @version = "1.0.0"
      @path = ""
      @prefix = ""
      @description = ""
    end
  end

  OPENAPI = OpenAPIConfig.new

  def self.openapi(title: "API", version: "1.0.0", path: "/openapi.json", prefix: nil, description: "")
    $facet_openapi_path = path.to_s # the router adds GET path -> facet/openapi#show
    OPENAPI.title = title.to_s
    OPENAPI.version = version.to_s
    OPENAPI.path = path.to_s
    OPENAPI.prefix = prefix.nil? ? "" : prefix.to_s
    OPENAPI.description = description.to_s
  end

  module OpenAPI
    SCHEMAS = {}       # model name -> JSON schema (String)
    ACTIONS = {}       # "controller_path#action" -> facts (Hash of Strings)

    # facet build: a model's schema.
    def self.schema(name, json)
      SCHEMAS[name] = json
    end

    # facet build: what an action takes and returns.
    #   model: "Post", body: '{"post": {...}}' (JSON or ""), secured: "1"/"", summary: ""
    def self.action(key, model: "", body: "", secured: "", summary: "")
      ACTIONS[key] = { "model" => model, "body" => body, "secured" => secured, "summary" => summary }
    end

    # Before Facet.run: `bin/<app> openapi` prints the document.
    def self.dispatch(argv)
      return unless argv[0].to_s == "openapi"
      Facet::APP.boot! # resolves which routes have an action
      puts JSON.pretty_generate(OpenAPI.document(Facet::APP.router.routes))
      exit(0)
    end

    #: (String) -> String
    def self.param_type(name)
      name == "id" || name.end_with?("_id") ? "integer" : "string"
    end

    def self.ref(model)
      { "$ref" => "#/components/schemas/" + model }
    end

    # The whole document as a Hash.
    def self.document(routes)
      cfg = OPENAPI
      prefix = cfg.prefix
      if prefix.empty?
        prefix = routes.any? { |r| r.pattern.start_with?("/api/") || r.pattern == "/api" } ? "/api" : "/"
      end
      paths = {}
      used = {}
      secured_any = false
      routes.each do |r|
        next if r.controller_path.start_with?("facet/")
        next unless prefix == "/" || r.pattern == prefix || r.pattern.start_with?(prefix.end_with?("/") ? prefix : prefix + "/")
        next if r.verb == "HEAD" || r.action_missing # resources' new/edit in an API controller
        # "/posts/:id" -> "/posts/{id}"
        opath = r.pattern.split("/").map { |s| s.start_with?(":") || s.start_with?("*") ? "{" + s[1..].to_s + "}" : s }.join("/")
        opath = "/" if opath.empty?
        item = paths[opath]
        if item.nil?
          item = {}
          paths[opath] = item
        end
        verb = r.verb.downcase
        next if item.key?(verb) # PATCH and PUT share update: both listed once each
        facts = ACTIONS[r.controller_path + "#" + r.action]
        model = facts.nil? ? "" : facts["model"].to_s
        op = {}
        op["operationId"] = (r.controller_path.tr("/", "_") + "_" + r.action + (verb == "put" ? "_put" : "")).to_s
        summary = facts.nil? ? "" : facts["summary"].to_s
        op["summary"] = summary.empty? ? OpenAPI.default_summary(r.action, model) : summary
        op["tags"] = [r.controller_path.split("/").last.to_s]
        params = []
        r.param_keys.each do |k|
          params << { "name" => k, "in" => "path", "required" => true, "schema" => { "type" => OpenAPI.param_type(k) } }
        end
        op["parameters"] = params unless params.empty?
        body = facts.nil? ? "" : facts["body"].to_s
        if !body.empty? && verb != "get" && verb != "delete"
          op["requestBody"] = { "required" => true,
                                "content" => { "application/json" => { "schema" => JSON.parse(body) } } }
        end
        op["responses"] = OpenAPI.responses(r.action, verb, model, used)
        if !facts.nil? && facts["secured"].to_s == "1"
          op["security"] = [{ "bearerAuth" => [] }]
          secured_any = true
        end
        item[verb] = op
      end
      comps = {}
      schemas = {}
      SCHEMAS.keys.sort.each { |m| schemas[m] = JSON.parse(SCHEMAS[m].to_s) if used.key?(m) }
      schemas["Errors"] = { "type" => "object", "properties" => { "errors" => { "type" => "object",
                                                                                "additionalProperties" => { "type" => "array", "items" => { "type" => "string" } } } } }
      comps["schemas"] = schemas
      comps["securitySchemes"] = { "bearerAuth" => { "type" => "http", "scheme" => "bearer" } } if secured_any
      info = { "title" => cfg.title, "version" => cfg.version }
      info["description"] = cfg.description unless cfg.description.empty?
      { "openapi" => "3.1.0", "info" => info, "paths" => paths, "components" => comps }
    end

    def self.default_summary(action, model)
      m = model.empty? ? "" : " " + model
      case action
      when "index" then "List" + (model.empty? ? "" : " " + Inflect.pluralize(model.downcase))
      when "show" then "Show" + m
      when "create" then "Create" + m
      when "update" then "Update" + m
      when "destroy" then "Delete" + m
      else action.tr("_", " ").capitalize
      end
    end

    def self.responses(action, verb, model, used)
      out = {}
      known = !model.empty? && SCHEMAS.key?(model)
      used[model] = true if known
      case action
      when "index"
        out["200"] = OpenAPI.json_response("OK", known ? { "type" => "array", "items" => OpenAPI.ref(model) } : nil)
      when "show"
        out["200"] = OpenAPI.json_response("OK", known ? OpenAPI.ref(model) : nil)
        out["404"] = { "description" => "Not found" }
      when "create"
        out["201"] = OpenAPI.json_response("Created", known ? OpenAPI.ref(model) : nil)
        out["422"] = OpenAPI.json_response("Invalid", OpenAPI.ref("Errors"))
      when "update"
        out["200"] = OpenAPI.json_response("OK", known ? OpenAPI.ref(model) : nil)
        out["404"] = { "description" => "Not found" }
        out["422"] = OpenAPI.json_response("Invalid", OpenAPI.ref("Errors"))
      when "destroy"
        out["204"] = { "description" => "Deleted" }
        out["404"] = { "description" => "Not found" }
      else
        out[verb == "post" ? "201" : "200"] = { "description" => "OK" }
      end
      out
    end

    def self.json_response(desc, schema)
      return { "description" => desc } if schema.nil?
      { "description" => desc, "content" => { "application/json" => { "schema" => schema } } }
    end
  end

  # GET /openapi.json (Facet.openapi's path): the document, built once.
  class OpenAPIController < Controller
    def show
      doc = $facet_openapi_json
      if doc.nil?
        doc = JSON.generate(OpenAPI.document(Facet::APP.router.routes))
        $facet_openapi_json = doc
      end
      render body: doc, content_type: "application/json; charset=utf-8"
    end

    def self.facet_action_id(name)
      name == "show" ? 0 : -1
    end

    def facet_action(id)
      id == 0 ? show : facet_no_action(id)
    end
  end
  CONTROLLERS["Facet::OpenapiController"] = OpenAPIController
end
