# The Rusp::Redis side of redis_feature_test.rb, compiled by Spinel:
#   client MODE URL  -> one line per result on stdout
require_relative "../../../../rusp"
require_relative "../../../net/tcp_client"
require_relative "../../../net/tls"
require_relative "../redis"

def out(label, v)
  puts label + "=" + (v.is_a?(Rusp::Redis::CommandError) ? "ERR:" + v.message.to_s : Rusp::JSON.generate([v]))
end

mode = ARGV[0].to_s
url = ARGV[1].to_s

case mode
when "basic"
  r = Rusp::Redis.new(url)
  out("ping", r.ping)
  first_id = r.call("CLIENT", "ID")
  bin = (0..255).map { |i| i.chr }.join.b
  out("set", r.set("rusp:t:bin", bin))
  got = r.get("rusp:t:bin").to_s.b
  out("binary_same", got == bin)
  out("set_px_nx", r.set("rusp:t:nx", "1", px: 5000, nx: true))
  out("set_nx_again", r.set("rusp:t:nx", "2", nx: true))
  r.del("rusp:t:n")
  out("incrby", r.incrby("rusp:t:n", 41))
  out("incr", r.call("INCR", "rusp:t:n"))
  cmds = []
  100.times { cmds << ["INCR", "rusp:t:p"] }
  r.del("rusp:t:p")
  res = r.pipeline(cmds)
  out("pipeline_size", res.size)
  out("pipeline_last", res[99])
  mixed = r.pipeline([["SET", "rusp:t:s", "x"], ["INCR", "rusp:t:s"], ["GET", "rusp:t:s"], ["HSET", "rusp:t:h", "a", "1", "b", "2"],
                      ["HGETALL", "rusp:t:h"], ["EXISTS", "rusp:t:nope"]])
  out("pipeline_mixed", mixed)
  begin
    r.call("NOSUCHCOMMAND", "x")
    out("unknown", "no error")
  rescue Rusp::Redis::CommandError => e
    out("unknown", e.message.to_s[0, 3])
  end
  out("still_works", r.call("GET", "rusp:t:s"))
  out("protocol", r.protocol)
  out("big", r.call("SET", "rusp:t:big", "x" * 300_000))
  out("big_len", r.call("STRLEN", "rusp:t:big"))
  out("big_get", r.get("rusp:t:big").to_s.bytesize)
  out("shared_same", Rusp.redis.equal?(Rusp.redis))
  out("same_connection", r.call("CLIENT", "ID") == first_id) # never reconnected along the way
when "resp3"
  r = Rusp::Redis.new(url, protocol: 3)
  r.call("DEL", "rusp:t:h3")
  r.call("HSET", "rusp:t:h3", "a", "1", "b", "2")
  out("protocol", r.protocol)
  out("hgetall", r.call("HGETALL", "rusp:t:h3"))
  out("smembers_type", r.call("SADD", "rusp:t:s3", "q"))
  out("set_reply", r.call("SMEMBERS", "rusp:t:s3"))
  out("null", r.call("GET", "rusp:t:absent"))
  out("double", r.call("ZINCRBY", "rusp:t:z3", "1.5", "m"))
when "auth"
  r = Rusp::Redis.new(url)
  begin
    out("ping", r.ping)
  rescue Rusp::Redis::Error => e
    out("ping", "error: " + e.message.to_s)
  end
  begin
    r3 = Rusp::Redis.new(url, protocol: 3)
    out("ping3", r3.ping)
    out("protocol3", r3.protocol)
  rescue Rusp::Redis::Error => e
    out("ping3", "error: " + e.message.to_s)
  end
when "db"
  r = Rusp::Redis.new(url)
  r.set("rusp:t:dbkey", "in-db")
  out("db", r.db)
  out("get", r.get("rusp:t:dbkey"))
when "reconnect"
  r = Rusp::Redis.new(url, timeout: 2.0)
  out("before", r.set("rusp:t:rc", "1"))
  $stdout.flush
  $stdin.gets
  out("after_get", r.get("rusp:t:rc"))
  out("after_set", r.set("rusp:t:rc", "2"))
  out("after_get2", r.get("rusp:t:rc"))
when "hostile"
  r = Rusp::Redis.new(url, timeout: 1.0)
  i = 0
  while i < 6
    begin
      v = r.call("GET", "k" + i.to_s)
      out("reply" + i.to_s, v)
    rescue Rusp::Redis::Error => e
      out("reply" + i.to_s, e.class.name.to_s.split("::").last.to_s)
    end
    i += 1
  end
when "pubsub"
  sub = Rusp::Redis.new(url)
  sub.subscribe_async(["rusp:t:ch"])
  pub = Rusp::Redis.new(url)
  got = []
  deadline = Time.now.to_f + 3
  sent = false
  while Time.now.to_f < deadline && got.size < 2
    if sub.readable?
      sub.drain(0.05).each { |m| got << m }
    end
    if !sent && got.size >= 1
      pub.publish("rusp:t:ch", "hello")
      sent = true
    end
    sleep 0.01
  end
  out("messages", got)
end
