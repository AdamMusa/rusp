# rusp_jobs

The job monitor, like Mission Control Jobs: queues, running, scheduled,
failed and finished jobs, with retry, discard and pause, live.

```ruby
# Gemfile (rusp new writes it; --skip-jobs leaves it out)
gem "rusp_jobs"

# config/routes.rb
mount Rusp::Jobs => "/jobs"
```

`monitor.rb` is the monitor. The job API (`Rusp::Job`, `ActiveJob::Base`,
queues, retries, recurring jobs) is Rusp's core, as Active Job is Rails'.
Docs: docs/modules.md#jobs.

## Remove it

Delete the gem line and the mount line. `rusp build` compiles the tool in
only when the routes mount it and the Gemfile names the gem, so the binary
is byte for byte the one the app would have had without it
(`test/modules_feature_test.rb` checks). A mount line whose gem the
Gemfile lacks stops the build with the line to add (`rusp gems:check
--fix` adds it).

The gem's version is Rusp's own; the rusp gem carries a copy, so `rusp new`
works before `bundle install`.

## License

MIT, as Rusp.
