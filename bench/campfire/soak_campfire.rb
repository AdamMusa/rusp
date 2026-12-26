# The Campfire workload of bench/soak.rb: the verification seed, started
# through bench/campfire/apps/rusp.sh, signed in with the verification
# loadgen (login and scrape: the session cookie, the CSRF token and the
# room page's stream identifiers), then reads, posts and WebSocket clients
# that subscribe to the room's streams and leave again.
require "open3"

module CampfireLoad
  HERE = __dir__
  REPO = File.expand_path("../..", HERE)

  def self.ports
    ENV["CAMPFIRE_PORTS"] || File.join(REPO, "bench/campfire-ports")
  end

  def self.seed
    ENV["CAMPFIRE_SEED"] || File.join(ports, "verification/fixtures/default")
  end

  def self.loadgen
    ENV["LOADGEN"] || File.join(ports, "verification/loadgen/target/release/loadgen")
  end

  # Copies the seed into data/ (db/ and files/, as compare.rb's
  # prepare_storage) and answers the environment the app runs with.
  def self.prepare(data, port)
    @data = data
    @port = port
    FileUtils.cp_r(File.join(seed, "db"), File.join(data, "db"))
    FileUtils.cp_r(File.join(seed, "storage"), File.join(data, "files"))
    FileUtils.mkdir_p(File.join(data, "logs"))
    @labels = JSON.parse(File.read(File.join(seed, "labels.json")))
    env = File.readlines(File.join(seed, "reference.env"), chomp: true)
              .reject { |l| l.empty? || l.start_with?("#") }.to_h { |l| l.split("=", 2) }
    env.merge("HTTP_PORT" => port.to_s, "CAMPFIRE_PORTS" => ports)
  end

  def self.argv(bin)
    ENV["RUSP_CAMPFIRE_BIN"] = bin
    [File.join(HERE, "apps/rusp.sh"), @data, @port.to_s]
  end

  def self.lg(*args)
    out, err, st = Open3.capture3(loadgen, *args)
    raise "loadgen #{args.first} failed: #{err.lines.last(3).join}" unless st.success?
    JSON.parse(out)
  end

  def self.ready(port)
    base = "http://127.0.0.1:#{port}"
    @room = Integer(@labels.fetch("rooms.watercooler"))
    @write_room = Integer(@labels.fetch("rooms.hq"))
    @cookie = lg("login", "--base", base, "--email", @labels.fetch("emails.david"), "--password", @labels.fetch("passwords.all")).fetch("cookie")
    s = lg("scrape", "--base", base, "--cookie", @cookie, "--room", @room.to_s)
    @csrf = s.fetch("csrf").to_s
    # scrape gives "Channel|signed stream name"; a subscription names them
    # as the page's turbo-cable-stream-source elements do
    @streams = s.fetch("streams").map do |x|
      ch, name = x.split("|", 2)
      JSON.generate(channel: ch, signed_stream_name: name)
    end
    start_pool((ENV["SOAK_CABLE_CLIENTS"] || "200").to_i)
  end

  # A pool of WebSocket clients held open (200 by default, 20 threads of 10),
  # each thread replacing one of its clients every second or so: the
  # subscribe/unsubscribe churn on top of a standing audience that hears
  # every post.
  def self.start_pool(n)
    h = { "Cookie" => @cookie, "Origin" => "http://127.0.0.1:#{PORT}" }
    per = 10
    (n / per).times do
      Thread.new do
        open = lambda do
          ws = WS.new(PORT, "/cable", h)
          ws.message
          @streams.each do |ident|
            ws.send_json(command: "subscribe", identifier: ident)
            ws.message
          end
          ws
        end
        clients = []
        per.times { clients << (open.call rescue nil); sleep 0.05 }
        loop do
          clients.compact.each(&:drain)
          sleep 0.8 + rand * 0.4
          i = rand(per)
          if rand(2).zero?
            # leave by unsubscribing first, then closing
            @streams.each { |ident| clients[i]&.send_json(command: "unsubscribe", identifier: ident) rescue nil }
          end
          clients[i]&.close
          clients[i] = (open.call rescue nil)
        end
      end
    end
  end

  def self.step(st)
    st[:c] ||= Conn.new(PORT)
    h = { "Cookie" => @cookie, "Origin" => "http://127.0.0.1:#{PORT}" }
    # SOAK_CF_MIX=read|post|ws: only that part of the load (to find which
    # part something grows with); default all three
    r = case ENV["SOAK_CF_MIX"]
        when "read" then 0
        when "post" then 5
        when "ws" then 9
        else rand(10)
        end
    if r < 5
      st[:c].request("GET", ["/rooms/#{@room}", "/users/me/sidebar", "/searches?q=coffee"].sample, headers: h)
    elsif r < 7
      body = URI.encode_www_form("message[body]" => "soak #{rand(1_000_000)}", "message[client_message_id]" => SecureRandom.hex(8),
                                 "authenticity_token" => @csrf)
      st[:c].request("POST", "/rooms/#{@write_room}/messages", body: body,
                     headers: h.merge("Content-Type" => "application/x-www-form-urlencoded", "X-CSRF-Token" => @csrf,
                                      "Accept" => "text/vnd.turbo-stream.html, text/html"))
    else
      # a WebSocket client: subscribe to the room page's streams, stay a
      # moment (it hears what is posted), leave
      ws = WS.new(PORT, "/cable", h)
      ws.message
      @streams.each do |ident|
        ws.send_json(command: "subscribe", identifier: ident)
        ws.message
      end
      ws.message(0.3 + rand)
      ws.close
    end
  end
end
