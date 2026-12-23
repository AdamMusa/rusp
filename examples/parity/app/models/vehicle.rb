class Vehicle < ApplicationRecord
  validates :name, presence: true
  before_save :refuse, if: -> { name == "refuse" }

  def kind
    "vehicle"
  end

  private

  def refuse
    throw :abort
  end
end
