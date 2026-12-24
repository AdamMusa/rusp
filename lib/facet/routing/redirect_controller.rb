module Facet
  # Answers redirect routes: `get "/old", to: redirect("/new")`,
  # `get "/stories/:name", to: redirect("/articles/%{name}", status: 302)`.
  # %{segment} is replaced by that path parameter (escaped).
  class RedirectController < Controller
    def show
      r = @route
      target = r.redirect_to
      r.param_keys.each do |k|
        target = target.gsub("%{" + k + "}", Params.escape(params[k].to_s))
      end
      redirect_to target, status: r.redirect_status, allow_other_host: true
    end

    def self.facet_action_id(name)
      name == "show" ? 0 : -1
    end

    def facet_action(id)
      id == 0 ? show : facet_no_action(id)
    end
  end
  CONTROLLERS["Facet::RedirectController"] = RedirectController
end
