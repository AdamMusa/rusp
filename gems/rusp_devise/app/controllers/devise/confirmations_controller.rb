# Email confirmation (devise :confirmable): the link's token confirms the account.
class Devise::ConfirmationsController < DeviseController
  def new
    self.resource = resource_class.new
    rusp_devise_render("confirmations/new")
  end

  def create
    self.resource = resource_class.new
    redirect_to new_session_path(resource_name),
                notice: "You will receive an email with instructions for how to confirm your email address in a few minutes.", status: devise_redirect_status
  end

  def show
    tok = params[:confirmation_token].to_s
    rec = tok.empty? ? nil : resource_class.find_by(confirmation_token: tok)
    if rec.nil?
      self.resource = resource_class.new
      resource.errors.add(:confirmation_token, :invalid)
      rusp_devise_render("confirmations/new", :unprocessable_entity)
      return
    end
    rec.confirm
    redirect_to new_session_path(resource_name), notice: "Your email address has been successfully confirmed."
  end
end
