# Signed in only (ApplicationController includes Authentication).
class AccountsController < ApplicationController
  def show
    render plain: "Signed in as #{Current.user.email_address}"
  end
end
