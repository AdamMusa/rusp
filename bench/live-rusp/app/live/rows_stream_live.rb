# The 1,000 rows as a stream: the event re-renders only the row it changed
# (stream_insert of a DOM id already there updates it in place).
class RowsStreamLive < Rusp::Live
  def mount(params)
    @rows = (1..1000).map { |i| Row.new(i) }
    stream :rows, @rows
  end

  def bump(params)
    row = @rows[params[:id].to_i - 1]
    return if row.nil?
    row.n += 1
    stream_insert :rows, row
  end
end
