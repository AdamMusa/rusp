# A Blade/ViewComponent-style component: Ruby class + template next to it.
class CardComponent < Facet::Component
  def initialize(title:, tone: "info")
    @title = title
    @tone = tone
  end
end
