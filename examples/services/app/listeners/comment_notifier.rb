# Queued: runs in the job runner, not in the request.
class CommentNotifier < Facet::Listener
  listen "comment.posted", queued: true

  def handle(event)
    comment = Comment.find(event[:comment_id])
    post = Post.find(comment.post_id)
    author = User.find(post.user_id)
    author.notify(CommentPosted.new(comment, post)) unless author.id == comment.user_id
  end
end
