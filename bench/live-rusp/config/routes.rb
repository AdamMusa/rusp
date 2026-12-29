# The live-view benchmark (bench/live_run.rb): the same three views as the
# Phoenix LiveView rival -- a counter, 1,000 rows of which one changes per
# event, a form validated on each change -- a ticker that every subscribed
# view shares (a broadcast), and a counter beside the rows (dashboard: what
# change tracking leaves unevaluated).
Rusp.routes do
  live "/counter", CounterLive
  live "/rows", RowsLive
  live "/rows-stream", RowsStreamLive
  live "/form", FormLive
  live "/ticker", TickerLive
  live "/dashboard", DashboardLive
  cable "/cable"
end
