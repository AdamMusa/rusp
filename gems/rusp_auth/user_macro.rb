# What the `auth` line of a model stands for (gem rusp_auth): `rusp build`
# puts these lines in its place, in the class body.
#
#   class User < ApplicationRecord
#     has_secure_password
#     auth
#   end
#
# Columns: email, password_digest, email_confirmed_at, otp_secret,
# otp_required, otp_last_step, otp_recovery_codes, magic_link_nonce (the
# migration `rusp new` writes). Nothing below is private: the lines join
# the model's own methods wherever `auth` stands.
has_many :sessions, dependent: :destroy
encrypts :otp_secret
validates :email, presence: true, uniqueness: true, format: { with: /\A[^@\s]+@[^@\s]+\z/ }
validate :rusp_auth_password_is_acceptable
before_validation :rusp_auth_normalize_email

PASSWORD_RESET_TTL = 15 * 60
EMAIL_CONFIRMATION_TTL = 3 * 24 * 3600
MAGIC_LINK_TTL = 15 * 60

# A signed, expiring token for a password reset link, bound to the
# password digest: it stops working once used.
def password_reset_token(expires_in = PASSWORD_RESET_TTL)
  auth_token("password_reset", expires_in)
end

def self.find_by_password_reset_token(token)
  find_by_auth_token("password_reset", token)
end

# A signed, expiring token for the email confirmation link, bound to the
# address (changing it invalidates older links).
def email_confirmation_token(expires_in = EMAIL_CONFIRMATION_TTL)
  auth_token("email_confirmation", expires_in)
end

def self.find_by_email_confirmation_token(token)
  find_by_auth_token("email_confirmation", token)
end

# A signed, expiring sign-in link, bound to magic_link_nonce:
# consume_magic_link! moves the nonce, so a link signs in once.
def magic_link_token(expires_in = MAGIC_LINK_TTL)
  auth_token("magic_link", expires_in)
end

def self.find_by_magic_link_token(token)
  find_by_auth_token("magic_link", token)
end

# One conditional UPDATE: of two requests with the same link, one wins.
def consume_magic_link!(nonce)
  User.where(id: id, magic_link_nonce: nonce).update_all(magic_link_nonce: nonce + 1) == 1
end

def email_confirmed?
  !email_confirmed_at.nil? && !email_confirmed_at.to_s.empty?
end

# Each consume step is one conditional UPDATE, checked by its changed-row
# count: of two requests using the same code or link at once, one wins.
def confirm_email!
  return false if email_confirmed?
  now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
  won = User.where(id: id, email_confirmed_at: nil).update_all(email_confirmed_at: now) == 1
  write_attribute("email_confirmed_at", now)
  won
end

# Marks TOTP time step `step` used; false when this or a later step already was.
def consume_otp_step!(step)
  User.where(id: id).where("otp_last_step < ?", step).update_all(otp_last_step: step) == 1
end

# Swaps the stored recovery-code digests `before` for `after`; false when
# another request changed them first.
def consume_recovery_codes!(before, after)
  User.where(id: id, otp_recovery_codes: before).update_all(otp_recovery_codes: after) == 1
end

# Sets the new password digest only if the digest is still `before` (the
# one the reset token was bound to): the token works once.
def reset_password_digest!(before)
  User.where(id: id, password_digest: before).update_all(password_digest: password_digest.to_s) == 1
end

def two_factor_enabled?
  otp_required == true
end

# "<id>.<expiry>.<hmac>": the HMAC covers the purpose, the id, the expiry
# and the value the token is bound to.
def auth_token(purpose, expires_in)
  data = "#{id}.#{Time.now.to_i + expires_in}"
  data + "." + User.auth_token_mac(purpose, data, auth_token_binding(purpose))
end

def auth_token_binding(purpose)
  return email.to_s if purpose == "email_confirmation"
  return "nonce:" + magic_link_nonce.to_i.to_s if purpose == "magic_link"
  password_digest.to_s
end

def self.find_by_auth_token(purpose, token)
  parts = token.to_s.split(".")
  return nil unless parts.size == 3
  return nil if parts[1].to_i < Time.now.to_i
  user = find_by(id: parts[0].to_i)
  return nil if user.nil?
  data = parts[0].to_s + "." + parts[1].to_s
  Rusp.secure_compare(parts[2].to_s, auth_token_mac(purpose, data, user.auth_token_binding(purpose))) ? user : nil
end

def self.auth_token_mac(purpose, data, binding)
  Rusp.hmac_sha256_hex(Rusp.secret, purpose + "|" + data + "|" + binding)
end

def rusp_auth_normalize_email
  self.email = email.to_s.strip.downcase
end

def rusp_auth_password_is_acceptable
  plain = @password_plain
  if plain.nil?
    errors.add(:password, "can't be blank") if password_digest.to_s.empty?
    return
  end
  min = Rusp::Auth::CONFIG.password_min.to_i
  max = Rusp::Auth::CONFIG.password_max.to_i
  errors.add(:password, "is too short (minimum is #{min} characters)") if plain.length < min
  errors.add(:password, "is too long (maximum is #{max} characters)") if plain.length > max
  conf = read_attribute("password_confirmation")
  errors.add(:password_confirmation, "doesn't match Password") if !conf.nil? && conf.to_s != plain
end
