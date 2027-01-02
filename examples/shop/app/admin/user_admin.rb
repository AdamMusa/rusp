# The admin resource for User (Users at /admin/users).
class UserAdmin < Rusp::Admin::Resource
  menu "Accounts"
  title_field :email
  columns :id, :email, :admin, :created_at
  search :email
  filters :admin, :created_at
  form :email, :admin, :password
  sort :created_at, :desc

  field :password, help: "Leave blank to keep the current password."

  # Only admins reach the panel at all (config/initializers/admin.rb); on top of that,
  # nobody deletes their own account from here.
  def authorize?(user, action, record)
    action != "destroy" || user.nil? || record.id != user.id
  end
end
