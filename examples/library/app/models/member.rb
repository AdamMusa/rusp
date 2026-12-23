# A library member: deleting one keeps the row (soft deletes).
class Member < ApplicationRecord
  soft_deletes
  validates :name, presence: true
  after_destroy :count_destroy

  def destroy_calls
    @destroy_calls.to_i
  end

  private

  def count_destroy
    @destroy_calls = @destroy_calls.to_i + 1
  end
end
