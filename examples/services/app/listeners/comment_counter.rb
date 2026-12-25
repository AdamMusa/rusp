# Synchronous: runs inside emit.
class CommentCounter < Rusp::Listener
  listen "comment.posted"

  def handle(event)
    Rusp.cache.increment("comments:#{event[:post_id]}")
  end
end
