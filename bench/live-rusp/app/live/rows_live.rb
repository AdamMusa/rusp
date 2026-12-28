class Row
  attr_reader :id, :label
  attr_accessor :n

  def initialize(id)
    @id = id
    @label = "row #{id}"
    @n = 0
  end
end

class RowsLive < Rusp::Live
  def mount(params)
    @rows = (1..1000).map { |i| Row.new(i) }
  end

  def bump(params)
    row = @rows[params[:id].to_i - 1]
    row.n += 1 if row
  end
end
