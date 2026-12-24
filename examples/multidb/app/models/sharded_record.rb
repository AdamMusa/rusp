# Horizontal sharding: the primary's tables, in the default shard or shard_one.
class ShardedRecord < ApplicationRecord
  self.abstract_class = true
  connects_to shards: { default: { writing: :primary }, shard_one: { writing: :shard_one } }
end
