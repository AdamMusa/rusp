# Sign in and out (devise_for's sessions routes).
class Devise::SessionsController < DeviseController
  before_action :require_no_authentication, only: [:new, :create]

  def new
    self.resource = resource_class.new
    rusp_devise_render("sessions/new")
  end

  def create
    p = devise_parameter_sanitizer.sanitize(:sign_in)
    rec = resource_class.find_for_authentication(email: p["email"].to_s)
    ok = !rec.nil? && rec.valid_password?(p["password"].to_s)
    if ok && rec.active_for_authentication? && !rec.confirmation_required?
      sign_in(rec)
      remember_me(rec) if Rusp::Record.truthy?(p["remember_me"])
      self.resource = rec
      yield rec if block_given?
      redirect_to after_sign_in_path_for(rec), notice: "Signed in successfully.", status: devise_redirect_status
      return
    end
    self.resource = resource_class.new
    resource.write_attribute("email", p["email"].to_s)
    flash.now[:alert] = ok && rec.confirmation_required? ? "You have to confirm your email address before continuing." : "Invalid Email or password."
    rusp_devise_render("sessions/new", :unprocessable_entity)
  end

  def destroy
    sign_out
    yield if block_given?
    redirect_to after_sign_out_path_for(resource_name), notice: "Signed out successfully.", status: devise_redirect_status
  end
end
