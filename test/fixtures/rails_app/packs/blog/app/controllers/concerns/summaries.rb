# Actions with no template of their own render a summary of what they set.
module Summaries
  private

  def default_render
    return super unless action_name == "summary"
    render plain: "assigns: #{view_assigns.keys.sort.join(",")}; context: #{view_context == self}"
  end
end
