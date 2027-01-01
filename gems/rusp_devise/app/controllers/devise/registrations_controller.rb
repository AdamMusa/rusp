# Sign up, edit and cancel the account (devise_for's registrations routes).
class Devise::RegistrationsController < DeviseController
  before_action :require_no_authentication, only: [:new, :create, :cancel]
  before_action :authenticate_scope!, only: [:edit, :update, :destroy]

  def new
    build_resource
    rusp_devise_render("registrations/new")
  end

  def create
    build_resource(sign_up_params)
    rec = resource
    if rec.save
      yield rec if block_given?
      if rec.active_for_authentication? && !rec.confirmation_required?
        sign_in(rec)
        redirect_to after_sign_up_path_for(rec), notice: "Welcome! You have signed up successfully.", status: devise_redirect_status
      else
        redirect_to after_inactive_sign_up_path_for(rec),
                    notice: "A message with a confirmation link has been sent to your email address. Please follow the link to activate your account.", status: devise_redirect_status
      end
      return
    end
    yield rec if block_given?
    rusp_devise_render("registrations/new", :unprocessable_entity)
  end

  def edit
    self.resource = current_user
    rusp_devise_render("registrations/edit")
  end

  def update
    self.resource = current_user
    rec = resource
    if update_resource(rec, account_update_params)
      yield rec if block_given?
      bypass_sign_in(rec)
      redirect_to after_update_path_for(rec), notice: "Your account has been updated successfully.", status: devise_redirect_status
      return
    end
    rusp_devise_render("registrations/edit", :unprocessable_entity)
  end

  def destroy
    current_user.destroy
    sign_out
    yield if block_given?
    redirect_to after_sign_out_path_for(resource_name),
                notice: "Bye! Your account has been successfully cancelled. We hope to see you again soon.", status: devise_redirect_status
  end

  def cancel
    session.delete("user_return_to")
    redirect_to new_registration_path(resource_name)
  end

  protected

  def sign_up_params
    devise_parameter_sanitizer.sanitize(:sign_up)
  end

  def account_update_params
    devise_parameter_sanitizer.sanitize(:account_update)
  end

  def update_resource(rec, attrs)
    rec.update_with_password(attrs)
  end

  def build_resource(attrs = nil)
    self.resource = attrs.nil? ? resource_class.new : resource_class.new(attrs)
  end

  def authenticate_scope!
    return nil unless current_user.nil?
    redirect_to new_session_path(resource_name), alert: "You need to sign in or sign up before continuing."
    nil
  end
end
