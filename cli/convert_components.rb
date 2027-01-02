# rusp convert: ViewComponent's components as Rusp's (Rusp::Component: a
# class with its own template, app/components/x_component.rb +
# x_component.html.erb, rendered with `render XComponent.new(...)`):
#
#   class X < ViewComponent::Base       class X < Rusp::Component
#   helpers.link_to(...)                link_to(...) (a component sees every helper)
#   <%= content %> in its template      <%= yield %> (the block it was rendered with)
#
# What has no counterpart (renders_one / renders_many slots,
# with_collection_parameter, content?, erb_template) is left as written and
# listed for a human.
module RuspCLI
  # A component file (or any app file naming ViewComponent) as Rusp's.
  #: (String, String) -> String
  def self.convert_view_component(src, rel)
    return src unless src.include?("ViewComponent") || rel.start_with?("app/components/")
    template = rel.start_with?("app/components/") && rel.end_with?(".erb")
    out = +""
    n = 0
    changed = false
    src.each_line do |line|
      n += 1
      t = line.sub(/<\s*(?:::)?ViewComponent::Base\b/, "< Rusp::Component")
      t = t.gsub(/(?<![\w.@])helpers\.(?=[a-z_])/, "") if rel.start_with?("app/components/")
      # (the block a component was rendered with: `yield` in Rusp's templates)
      t = t.gsub(/(<%=\s*)content(\s*%>)/) { "#{$1}yield#{$2}" } if template
      changed = true if t != line
      code = gen_strip_comment(t.chomp)
      if (m = code.match(/\b(renders_one|renders_many|with_collection_parameter|with_collection|erb_template|content\?)/))
        convert_human("#{rel}:#{n}", m[1].to_s, "ViewComponent's #{m[1]}: Rusp's components take named slots (`slot :name do` ... `yield :name`) " \
                                                  "and render lists with `render partial:` / each (docs/views-and-frontend.md)")
      end
      out << t
    end
    $cv_notes << "ViewComponent's component as Rusp's (Rusp::Component)" if changed
    out
  end
end
