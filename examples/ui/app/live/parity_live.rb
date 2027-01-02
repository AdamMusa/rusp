# Counts how often a slot was evaluated (ParityLive's change-tracking check).
class LiveProbe
  attr_reader :count

  def initialize
    @count = 0
  end

  def seen(v)
    @count += 1
    "b=#{v}"
  end
end

# A row of ParityLive's list (loop items kept by their values).
class ParityItem
  attr_reader :id, :label
  attr_accessor :n

  def initialize(id)
    @id = id
    @label = +"item #{id}"
    @n = 0
  end
end

# A live page of every JS command and the client bindings
# (test/browser/live_js.mjs drives it; test/views_feature_test.rb reads its
# encodings and its change tracking over the socket).
class ParityLive < Rusp::Live
  def mount(params)
    @a = 0
    @b = 0
    @tick = 0
    @report = -1
    @rm = true
    @probe = LiveProbe.new
    @items = (1..5).map { |i| ParityItem.new(i) }
  end

  def bump_item(params)
    it = @items[params[:i].to_i]
    it.n += 1 if it
  end

  # (in place: the same String, changed)
  def rename_item(params)
    it = @items[params[:i].to_i]
    it.label << "!" if it
  end

  def drop_first
    @items.shift
  end

  def touch_a
    @a += 1
  end

  def touch_b
    @b += 1
  end

  # (reads @probe: its slot is evaluated in this render, after the count is taken)
  def report
    @report = @probe.count
  end

  def patch_all
    @tick += 1
  end

  def drop_rm
    @rm = false
  end

  def server_js
    exec_js(Rusp::JS.add_class("from-server"), to: "#srv")
    push_event("hello", { "n" => 1 })
  end

  def ping(params)
    reply({ "pong" => params[:n].to_s })
  end

  # The view's flash: shown at once, cleared by lv:clear-flash, handed to
  # the next page by a redirect.
  def save
    put_flash :notice, "Saved"
  end

  def save_and_leave
    put_flash :notice, "Saved, then left"
    redirect to: "/live/parity"
  end
end
