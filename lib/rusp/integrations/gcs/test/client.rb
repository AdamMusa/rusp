# A small program (compiled by Spinel in gcs_feature_test.rb) that drives
# Rusp::GCS and Rusp::GoogleAuth against the fake Google services and
# prints what it got, one result per line.
require_relative "../../../../rusp"
require_relative "../../../record/base"
require_relative "../../../net/http_client"
require_relative "../../../crypto/rsa"
require_relative "../../../storage/storage"
require_relative "../google_auth"
require_relative "../gcs"
require_relative "../service"

def say(s)
  puts s
  $stdout.flush
end

cmd = ARGV[0].to_s
begin
  case cmd
  when "roundtrip"
    Rusp::GCS.put("dir/hello world.txt", "hello from rusp", "text/plain")
    say "get=" + Rusp::GCS.get("dir/hello world.txt").to_s
    say "head=" + Rusp::GCS.head?("dir/hello world.txt").to_s
    svc = Rusp::Storage.service_named("gcs")
    svc.put("blob-1", "\x00\x01binary\xff".b, "application/octet-stream")
    say "svc=" + svc.get("blob-1").to_s.unpack1("H*").to_s
    say "missing=" + (Rusp::GCS.get("nope").nil? ? "nil" : "found")
    Rusp::GCS.delete("dir/hello world.txt")
    say "head_after_delete=" + Rusp::GCS.head?("dir/hello world.txt").to_s
    say "delete_missing=" + Rusp::GCS.delete("dir/hello world.txt").to_s
  when "tokens"
    a = Rusp::GoogleAuth.access_token
    b = Rusp::GoogleAuth.access_token
    say "cached=" + (a == b).to_s
    sleep ARGV[1].to_s.to_i
    c = Rusp::GoogleAuth.access_token
    say "refreshed=" + (a != c).to_s
  when "url"
    u1 = Rusp::GCS.signed_url(ARGV[1].to_s, 300, disposition: "attachment; filename=\"x y.txt\"", content_type: "text/plain")
    u2 = Rusp::GCS.signed_url(ARGV[1].to_s, 300, disposition: "attachment; filename=\"x y.txt\"", content_type: "text/plain")
    say "url=" + u1
    say "same=" + (u1 == u2).to_s
    say "short=" + Rusp::GCS.signed_url(ARGV[1].to_s, 1)
  when "puturl"
    say "url=" + Rusp::GCS.signed_put_url(ARGV[1].to_s, 600, ARGV[2].to_s, ARGV[3].to_s.to_i)
    Rusp::GCS.put_headers(ARGV[2].to_s, ARGV[3].to_s.to_i).each { |k, v| say "header=" + k + ": " + v }
  when "sign"
    say "email=" + Rusp::GoogleAuth.client_email
    say "sig=" + Rusp::GoogleAuth.sign("rusp").unpack1("H*").to_s
  else
    say "usage: client roundtrip|tokens N|url KEY|puturl KEY TYPE|sign"
  end
rescue Rusp::Error => e
  say "error=" + e.class.name.to_s + ": " + e.message
end
