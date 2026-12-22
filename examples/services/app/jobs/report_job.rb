class ReportJob < Facet::Job
  def perform(args)
    Facet.log("report: #{args["kind"]} -- #{Post.count} posts, #{Comment.count} comments")
  end
end
