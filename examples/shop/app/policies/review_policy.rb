# Reviews are customers' words: the admin may hide nothing by deleting.
class ReviewPolicy < ApplicationPolicy
  def index?
    true
  end

  def show?
    true
  end

  def create?
    true
  end

  def update?
    true
  end

  def destroy?
    false
  end
end
