# A counter beside the 1,000 rows (bench/live_run.rb's "dashboard" cell,
# Rusp alone): `inc` changes only @count, so change tracking leaves the
# rows' loop unevaluated; `bump` changes one row, as in RowsLive.
class DashboardLive < Rusp::Live
  def mount(params)
    @count = 0
    @rows = (1..1000).map { |i| Row.new(i) }
  end

  def inc
    @count += 1
  end

  def bump(params)
    row = @rows[params[:id].to_i - 1]
    row.n += 1 if row
  end
end
