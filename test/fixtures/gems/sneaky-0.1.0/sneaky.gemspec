# Passes the source scan, refused by Spinel: only the probe (and the build)
# can tell. test/gems_feature_test.rb checks both report lib/sneaky.rb:9.
Gem::Specification.new do |spec|
  spec.name = "sneaky"
  spec.version = "0.1.0"
  spec.summary = "Refused by Spinel, not by the scan"
  spec.require_paths = ["lib"]
end
