# devise, provided by Rusp

An app written for [Devise](https://github.com/heartcombo/devise) keeps its
code: `gem "devise"` stays in the Gemfile, and Rusp's resolver satisfies it
with this directory (integration.rusp: `provides devise`). Nothing of the
gem itself is fetched or compiled.

What works as in Devise:

- **The model:** `devise :database_authenticatable, :registerable,
  :recoverable, :rememberable, :validatable` (and `:trackable`,
  `:confirmable`, `:lockable`, `:timeoutable`, `:omniauthable`, accepted).
  `password=` writes a bcrypt digest to `encrypted_password`, the format
  Devise writes, so the users of an existing database sign in as before;
  `valid_password?`, `password_confirmation`, `remember_me`,
  `current_password`; validatable's checks (email present, well formed and
  unique without regard to case; password present, confirmed,
  `config.password_length` long); email stripped and lower-cased;
  `send_reset_password_instructions`, `reset_password_by_token`,
  `update_with_password`, `find_for_authentication`.
- **The routes:** `devise_for :users` with `controllers:`, `skip:`,
  `only:`, `path:`, `path_names:` (sign_in, sign_out, sign_up, password,
  registration, confirmation, unlock, edit, cancel), `sign_out_via:`, the
  route names Devise gives (`new_user_session`, `destroy_user_session`,
  `user_registration`, `edit_user_password`...), and `devise_scope`.
- **The controllers:** sessions, registrations, passwords, confirmations and
  unlocks, with Devise's flash messages and redirects; an app's subclass
  (`Users::RegistrationsController < Devise::RegistrationsController`, with
  `super do |user| ... end`) and its own views (`app/views/devise/...`,
  `app/views/users/...`) win over these. `devise_parameter_sanitizer.permit(:sign_up,
  keys: [:name])`, `after_sign_in_path_for`, `after_sign_out_path_for`,
  `after_sign_up_path_for`, stored locations.
- **The helpers:** `authenticate_user!` (a visitor goes to the sign-in page
  and comes back after signing in; JSON requests get 401), `current_user`,
  `user_signed_in?`, `user_session`, `sign_in`, `sign_out`, `devise_mapping`,
  `resource`, `resource_name`, and the scope's paths (`session_path(:user)`,
  `edit_password_url(user, reset_password_token: t)`...).
- **The mail:** Devise::Mailer's reset-password and confirmation messages.
- **The configuration:** `Devise.setup do |config| ... end` with the settings
  config/initializers/devise.rb has (those Rusp has no use for are kept and
  ignored; `require "devise/orm/active_record"` loads nothing).
- **The tests:** `include Devise::Test::IntegrationHelpers`, then
  `sign_in users(:one)` and `sign_out :user`.

One scope, `:user` (the model `devise_for :users` names), as almost every
app has. Not there: Warden's API (`warden.authenticate!`), OmniAuth
callbacks (Rusp's OAuth is `Rusp::OAuth`), and the JWT and two-factor
extensions.

`test/devise_feature_test.rb` builds an app written for Devise and runs
its tests under `rusp test`.
