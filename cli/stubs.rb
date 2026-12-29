# What `rusp generate controller` writes into a new controller, its views
# and the routes, and what the language server's quick fixes create (a
# missing controller, action, view, partial or route): one text for both.
# Plain Ruby that Spinel compiles too (gems/rusp_lsp requires it).
module RuspStubs
  # A controller with these actions (empty methods).
  #: (String, Array[String]) -> String
  def self.controller(cls, actions)
    body = actions.map { |a| action(a, "  ") }.join("\n")
    "class #{cls} < ApplicationController\n#{body}end\n"
  end

  # One empty action, indented by pad.
  #: (String, String) -> String
  def self.action(name, pad)
    "#{pad}def #{name}\n#{pad}end\n"
  end

  # A view of an action (file: its path, app/views/<dir>/<action>.<format>.erb).
  #: (String) -> String
  def self.view(file)
    key = file.delete_prefix("app/views/").sub(/\..*\z/, "")
    base = File.basename(key)
    return "<%# #{file} %>\n" if base.start_with?("_")
    if file.end_with?(".turbo_stream.erb")
      return "<%= turbo_stream.replace \"#{base}\" do %>\n  <p>Find me in #{file}</p>\n<% end %>\n"
    end
    return "{}\n" if file.end_with?(".json.erb")
    ctrl = camelize(File.dirname(key))
    "<h1>#{ctrl}##{base}</h1>\n<p>Find me in #{file}</p>\n"
  end

  # The route of a controller's action that is not one of resources' (a
  # GET at /<path>/<action>), as a line of config/routes.rb.
  #: (String, String) -> String
  def self.route(path, action)
    "  get \"/#{path}/#{action}\", to: \"#{path}##{action}\"\n"
  end

  # posts/archive -> Posts::Archive; admin_users -> AdminUsers.
  #: (String) -> String
  def self.camelize(s)
    s.split("/").map { |part| part.split("_").map { |w| w[0].to_s.upcase + w[1, w.length].to_s.downcase }.join }.join("::")
  end
end
