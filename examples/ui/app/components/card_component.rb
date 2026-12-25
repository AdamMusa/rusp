# A Blade/ViewComponent-style component: Ruby class + template next to it.
class CardComponent < Rusp::Component
  def initialize(title:, tone: "info")
    @title = title
    @tone = tone
  end
end
