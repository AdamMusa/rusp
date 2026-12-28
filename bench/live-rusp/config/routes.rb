# The live-view benchmark (bench/live_run.rb): the same three views as the
# Phoenix LiveView rival -- a counter, 1,000 rows of which one changes per
# event, a form validated on each change.
Rusp.routes do
  live "/counter", CounterLive
  live "/rows", RowsLive
  live "/rows-stream", RowsStreamLive
  live "/form", FormLive
  cable "/cable"
end
