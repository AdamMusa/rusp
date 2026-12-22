class PostPolicy < ApplicationPolicy
  def index?
    true
  end

  def show?
    true
  end

  def create?
    !user.nil?
  end

  def update?
    !user.nil? && (user.id == record.user_id || user.admin?)
  end

  def destroy?
    update?
  end

  def comment?
    !user.nil?
  end
end
