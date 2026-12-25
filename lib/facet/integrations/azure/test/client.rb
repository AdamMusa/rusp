# A small program (compiled by Spinel in azure_feature_test.rb) that drives
# Facet::Azure against the fake Blob service and prints what it got.
require_relative "../../../../facet"
require_relative "../../../record/base"
require_relative "../../../net/http_client"
require_relative "../../../storage/storage"
require_relative "../azure"
require_relative "../service"

def say(s)
  puts s
  $stdout.flush
end

begin
  case ARGV[0].to_s
  when "roundtrip"
    Facet::Azure.put("dir/hello world.txt", "hello from facet", "text/plain")
    say "get=" + Facet::Azure.get("dir/hello world.txt").to_s
    say "head=" + Facet::Azure.head?("dir/hello world.txt").to_s
    svc = Facet::Storage.service_named("azure")
    svc.put("blob-1", "\x00\x01binary\xff".b, "application/octet-stream")
    say "svc=" + svc.get("blob-1").to_s.unpack1("H*").to_s
    svc.put("empty", "", "text/plain")
    say "empty=" + svc.get("empty").to_s.bytesize.to_s
    say "missing=" + (Facet::Azure.get("nope").nil? ? "nil" : "found")
    Facet::Azure.delete("dir/hello world.txt")
    say "head_after_delete=" + Facet::Azure.head?("dir/hello world.txt").to_s
    say "delete_missing=" + Facet::Azure.delete("dir/hello world.txt").to_s
  when "url"
    say "url=" + Facet::Azure.sas_url(ARGV[1].to_s, 300, disposition: "attachment; filename=\"x y.txt\"", content_type: "text/plain")
    say "expired=" + Facet::Azure.sas_url(ARGV[1].to_s, 60, now: Time.now.to_i - 3600)
  when "puturl"
    say "url=" + Facet::Azure.sas_put_url(ARGV[1].to_s, 600)
    Facet::Azure.put_headers(ARGV[2].to_s).each { |k, v| say "header=" + k + ": " + v }
  else
    say "usage: client roundtrip|url KEY|puturl KEY TYPE"
  end
rescue Facet::Error => e
  say "error=" + e.class.name.to_s + ": " + e.message
end
