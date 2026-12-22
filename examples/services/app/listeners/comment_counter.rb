# Synchronous: runs inside emit.
class CommentCounter < Facet::Listener
  listen "comment.posted"

  def handle(event)
    Facet.cache.increment("comments:#{event[:post_id]}")
  end
end
