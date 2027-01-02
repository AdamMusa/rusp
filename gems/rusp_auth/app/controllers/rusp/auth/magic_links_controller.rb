# Passwordless sign-in (gem rusp_auth): a link mailed to the address signs
# in once, within 15 minutes. Opening it shows a button (a POST): mail
# scanners that fetch links do not use it up.
class Rusp::Auth::MagicLinksController < ApplicationController
  rate_limit to: 10, within: 180, only: [:create, :consume]

  def new
    render "auth/magic_links/new"
  end

  def create
    user = User.find_by(email: params[:email].to_s.strip.downcase)
    if user
      AuthenticationMailer.new.magic_link(user, auth_url(Rusp::Auth.path("/magic_links/#{user.magic_link_token}"))).deliver_later
    end
    redirect_to Rusp::Auth.path("/sign_in"), notice: "We sent you a sign-in link (if a user with that email address exists)."
  end

  def show
    @token = params[:token].to_s
    if User.find_by_magic_link_token(@token).nil?
      redirect_to Rusp::Auth.path("/magic_links/new"), alert: "That sign-in link is invalid, used or expired."
    else
      render "auth/magic_links/show"
    end
  end

  def consume
    user = User.find_by_magic_link_token(params[:token].to_s)
    if user.nil? || !user.consume_magic_link!(user.magic_link_nonce.to_i)
      redirect_to Rusp::Auth.path("/magic_links/new"), alert: "That sign-in link is invalid, used or expired."
      return
    end
    user.confirm_email! # the link proved the address
    if two_factor_challenge_for?(user)
      start_two_factor_challenge(user, false)
      redirect_to Rusp::Auth.path("/two_factor/challenge")
    else
      start_new_session_for(user)
      redirect_to after_sign_in_path_for(user), notice: "Signed in."
    end
  end
end
