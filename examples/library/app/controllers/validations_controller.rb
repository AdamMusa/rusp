# POST /validate: Facet::Validator on raw params, Laravel style.
class ValidationsController < ApplicationController
  skip_forgery_protection

  def create
    errors = Facet::Validator.check(params, title: "required|max:120", email: "required|email",
                                            age: "nullable|integer|min:18", role: "nullable|in:admin,editor",
                                            password: "nullable|min:8|confirmed")
    if errors.any?
      render json: { "errors" => errors.to_h, "messages" => errors.full_messages }, status: :unprocessable_entity
    else
      render json: { "ok" => true, "data" => Facet::Validator.validated(params, title: "", email: "", age: "") }
    end
  end
end
