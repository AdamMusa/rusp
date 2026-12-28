class Zeity::Shapes::Square < Zeity::Shapes::Base
  def describe
    "square of #{side}: #{side * side}"
  end
end
