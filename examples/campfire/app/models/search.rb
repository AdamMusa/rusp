class Search < ApplicationRecord
  belongs_to :user

  # find_or_create_by(query:).touch, then keep the ten most recent.
  def self.record(user, query)
    s = Search.find_by(user_id: user.id, query: query)
    now = Clock.now_db
    if s
      s.update_columns(updated_at: now)
    else
      Search.create!(user_id: user.id, query: query, created_at: now, updated_at: now)
      keep = Search.where(user_id: user.id).order(updated_at: :desc).limit(10).pluck(:id)
      Search.where(user_id: user.id).where.not(id: keep).delete_all
    end
  end
end
