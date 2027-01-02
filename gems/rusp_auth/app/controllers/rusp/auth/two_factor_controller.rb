# Two-factor sign-in with an authenticator app (TOTP, RFC 6238) and
# single-use recovery codes (gem rusp_auth).
#
#   GET    /two_factor                 set up (secret + otpauth link) or manage
#   POST   /two_factor                 turn on: the first code proves the app has the secret
#   DELETE /two_factor                 turn off (asks for the password)
#   POST   /two_factor/recovery_codes  new recovery codes
#   GET    /two_factor/challenge       after the password, at sign in
#   POST   /two_factor/challenge       the code (or a recovery code)
class Rusp::Auth::TwoFactorController < ApplicationController
  before_action :require_authentication, except: [:challenge, :verify]
  rate_limit to: 10, within: 180, only: [:create, :verify, :destroy]

  def show
    @user = current_user
    unless @user.two_factor_enabled?
      if @user.otp_secret.to_s.empty?
        @user.update_column(:otp_secret, Rusp::TOTP.random_secret)
        @user.reload
      end
      @secret = @user.otp_secret.to_s
      @uri = Rusp::TOTP.provisioning_uri(@secret, @user.email.to_s, issuer: Rusp::Auth::CONFIG.two_factor_issuer.to_s)
      @qr = Rusp::QRCode.svg(@uri)
    end
    @remaining = Rusp::TOTP.remaining_codes(@user.otp_recovery_codes.to_s)
    render "auth/two_factor/show"
  end

  def create
    user = current_user
    step = Rusp::TOTP.verify(user.otp_secret.to_s, params[:code].to_s)
    if step.nil?
      redirect_to Rusp::Auth.path("/two_factor"), alert: "That code didn't match. Check your authenticator app's clock and try again."
      return
    end
    @codes = Rusp::TOTP.recovery_codes
    user.update_columns(otp_required: true, otp_last_step: step, otp_recovery_codes: Rusp::TOTP.digest_codes(@codes))
    flash.now[:notice] = "Two-factor sign-in is on."
    render "auth/two_factor/recovery_codes"
  end

  def regenerate
    user = current_user
    unless user.two_factor_enabled?
      redirect_to Rusp::Auth.path("/two_factor")
      return
    end
    @codes = Rusp::TOTP.recovery_codes
    user.update_column(:otp_recovery_codes, Rusp::TOTP.digest_codes(@codes))
    render "auth/two_factor/recovery_codes"
  end

  def destroy
    user = current_user
    if user.authenticate(params[:password].to_s)
      user.update_columns(otp_required: false, otp_secret: nil, otp_last_step: 0, otp_recovery_codes: nil)
      redirect_to Rusp::Auth.path("/two_factor"), notice: "Two-factor sign-in is off.", status: :see_other
    else
      redirect_to Rusp::Auth.path("/two_factor"), alert: "Wrong password.", status: :see_other
    end
  end

  def challenge
    if two_factor_pending_user.nil?
      redirect_to Rusp::Auth.path("/sign_in"), alert: "Please sign in first."
    else
      render "auth/two_factor/challenge"
    end
  end

  def verify
    user = two_factor_pending_user
    if user.nil?
      redirect_to Rusp::Auth.path("/sign_in"), alert: "Please sign in again."
      return
    end
    # Per account, whatever the address: the per-IP rate limit alone let
    # a botnet holding the password walk the million codes.
    if Rusp.throttled?("two_factor:#{user.id}", 10, 900)
      clear_two_factor_challenge
      redirect_to Rusp::Auth.path("/sign_in"), alert: "Too many attempts. Try signing in again later."
      return
    end
    code = params[:code].to_s.strip
    ok = false
    step = Rusp::TOTP.verify(user.otp_secret.to_s, code, after: user.otp_last_step.to_i)
    if step && user.consume_otp_step!(step)
      ok = true
    elsif step.nil?
      before = user.otp_recovery_codes.to_s
      rest = Rusp::TOTP.use_recovery_code(before, code)
      ok = true if rest && user.consume_recovery_codes!(before, rest)
    end
    if ok
      remember = session[:otp_remember].to_s == "1"
      clear_two_factor_challenge
      start_new_session_for(user, remember: remember)
      redirect_to after_sign_in_path_for(user), notice: "Signed in."
    else
      @error = "That code didn't work."
      render "auth/two_factor/challenge", status: :unprocessable_entity
    end
  end
end
