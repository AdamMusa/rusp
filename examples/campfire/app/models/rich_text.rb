# The action_text_rich_texts table: a message's body is the row (record_type "Message",
# record_id, name "body"), its HTML as Lexxy (or Trix, for older ones) wrote it.
class RichText < ApplicationRecord
  self.table_name = "action_text_rich_texts"
end
