# Locked accounts (devise :lockable): the link's token unlocks the account.
class Devise::UnlocksController < DeviseController
  def new
    self.resource = resource_class.new
    rusp_devise_render("unlocks/new")
  end

  def create
    redirect_to new_session_path(resource_name),
                notice: "You will receive an email with instructions for how to unlock your account in a few minutes.", status: devise_redirect_status
  end

  def show
    tok = params[:unlock_token].to_s
    rec = tok.empty? ? nil : resource_class.find_by(unlock_token: Devise.token_digest("unlock_token", tok))
    if rec.nil?
      self.resource = resource_class.new
      resource.errors.add(:unlock_token, :invalid)
      rusp_devise_render("unlocks/new", :unprocessable_entity)
      return
    end
    rec.write_attribute("locked_at", nil)
    rec.write_attribute("failed_attempts", 0) if rec.has_attribute?("failed_attempts")
    rec.save(validate: false)
    redirect_to new_session_path(resource_name), notice: "Your account has been unlocked successfully. Please sign in to continue."
  end
end
