# A signed-in browser. The cookie holds a signed random token; deleting
# the row signs that browser out.
class Session < ApplicationRecord
  belongs_to :user
end
