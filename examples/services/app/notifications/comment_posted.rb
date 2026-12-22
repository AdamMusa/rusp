class CommentPosted < Facet::Notification
  def initialize(comment, post)
    @comment = comment
    @post = post
  end

  def via
    [:database, :mail, :broadcast]
  end

  def to_database
    { "comment_id" => @comment.id, "post_id" => @post.id, "post_title" => @post.title.to_s, "body" => @comment.body.to_s }
  end

  def to_mail
    mail to: notifiable.email.to_s, subject: "New comment on #{@post.title}", body: @comment.body.to_s
  end
end
