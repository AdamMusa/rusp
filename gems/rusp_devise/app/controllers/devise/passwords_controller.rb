# Forgotten passwords: the reset link by mail, then a new password
# (devise_for's passwords routes).
class Devise::PasswordsController < DeviseController
  before_action :require_no_authentication

  def new
    self.resource = resource_class.new
    rusp_devise_render("passwords/new")
  end

  def create
    self.resource = resource_class.send_reset_password_instructions(resource_params)
    if resource.errors.empty?
      yield resource if block_given?
      redirect_to after_sending_reset_password_instructions_path_for(resource_name),
                  notice: "You will receive an email with instructions on how to reset your password in a few minutes.", status: devise_redirect_status
      return
    end
    rusp_devise_render("passwords/new", :unprocessable_entity)
  end

  def edit
    self.resource = resource_class.new
    resource.write_attribute("reset_password_token", params[:reset_password_token].to_s)
    rusp_devise_render("passwords/edit")
  end

  def update
    self.resource = resource_class.reset_password_by_token(resource_params)
    rec = resource
    if rec.errors.empty?
      yield rec if block_given?
      if Devise::CONFIG.sign_in_after_reset_password
        sign_in(rec)
        redirect_to after_resetting_password_path_for(rec), notice: "Your password has been changed successfully. You are now signed in.", status: devise_redirect_status
      else
        redirect_to after_resetting_password_path_for(rec), notice: "Your password has been changed successfully.", status: devise_redirect_status
      end
      return
    end
    resource.write_attribute("reset_password_token", params.fetch(resource_name, {})[:reset_password_token].to_s) if resource.has_attribute?("reset_password_token")
    rusp_devise_render("passwords/edit", :unprocessable_entity)
  end
end
