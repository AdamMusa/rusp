class ReportJob < Rusp::Job
  def perform(args)
    Rusp.log("report: #{args["kind"]} -- #{Post.count} posts, #{Comment.count} comments")
  end
end
