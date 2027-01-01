# The base of Devise's controllers (as Devise.parent_controller, the
# app's ApplicationController): the resource being signed in or up, the
# parameters each action takes, and the view an app may override
# (app/views/<its controller>/..., app/views/devise/..., then Rusp's).
class DeviseController < ApplicationController
  def devise_controller?
    true
  end

  def resource_name
    Devise.default_scope
  end

  def scope_name
    resource_name
  end

  def resource_class
    Devise.model_for(resource_name)
  end

  def resource
    @rusp_devise_resource
  end

  def resource=(rec)
    @rusp_devise_resource = rec
  end

  def devise_parameter_sanitizer
    s = @rusp_devise_sanitizer
    return s unless s.nil?
    s = Devise::ParameterSanitizer.new(params, resource_name)
    @rusp_devise_sanitizer = s
    s
  end

  def resource_params
    params.fetch(resource_name, {})
  end

  def after_sign_up_path_for(rec)
    after_sign_in_path_for(rec)
  end

  def after_inactive_sign_up_path_for(_rec)
    rusp_devise_root
  end

  def after_update_path_for(rec)
    signed_in_root_path(rec)
  end

  def after_resetting_password_path_for(rec)
    Devise::CONFIG.sign_in_after_reset_password ? after_sign_in_path_for(rec) : new_session_path(resource_name)
  end

  def after_sending_reset_password_instructions_path_for(scope)
    new_session_path(scope)
  end

  private

  # Signed in already: Devise's sign-in and sign-up pages send the user on.
  def require_no_authentication
    return nil if current_user.nil?
    redirect_to after_sign_in_path_for(current_user), alert: "You are already signed in."
    nil
  end

  # Devise's responder: the status of the redirect after a form's POST,
  # PUT or DELETE (config.responder.redirect_status; :found unless the
  # initializer says otherwise, :see_other in what Rails 7 generates).
  def devise_redirect_status
    Devise::CONFIG.responder.redirect_status
  end

  # The page of an action: the app's controller's own view, else
  # app/views/devise/..., as Devise's view paths look them up.
  def rusp_devise_render(name, status = :ok)
    own = controller_path + "/" + name.split("/").last.to_s
    tpl = rusp_view?(own) ? own : "devise/" + name
    render tpl, status: (status == :ok ? 200 : (status == :unprocessable_entity ? Devise::CONFIG.responder.error_status : status))
  end
end
