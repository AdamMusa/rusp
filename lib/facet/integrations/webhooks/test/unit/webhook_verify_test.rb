# Facet::SigV4 against Amazon's published SigV4 examples, and incoming
# webhook verification (Facet::Webhook.stripe_valid? / github_valid? /
# hmac_valid?) against GitHub's documented example and HMACs computed
# with OpenSSL.
class IntegrationsWebhookVerifyTest < Facet::TestCase
  BODY = "{\"id\":\"evt_1\",\"object\":\"event\"}"
  V1 = "0c8670ed117751cc551a20e35839447075c42800ea3cf3e8a2fbda99cd1e6edd" # OpenSSL: HMAC-SHA256("whsec_test_secret", "1700000000." + BODY)

  def test_stripe_signature
    assert Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v1=#{V1}", "whsec_test_secret", now: 1_700_000_100)
    assert Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v1=#{"0" * 64},v1=#{V1},v0=abc", "whsec_test_secret", now: 1_700_000_000)
    assert Facet::Webhook.stripe_valid?(BODY, "t=1700000000, v1=#{V1.upcase}", "whsec_test_secret", now: 1_700_000_000)
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v1=#{V1}", "whsec_test_secret", now: 1_700_000_301), "too old"
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v1=#{V1}", "whsec_test_secret", now: 1_699_999_000), "from the future"
    refute Facet::Webhook.stripe_valid?(BODY + " ", "t=1700000000,v1=#{V1}", "whsec_test_secret", now: 1_700_000_000)
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000001,v1=#{V1}", "whsec_test_secret", now: 1_700_000_000)
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v1=#{V1}", "other", now: 1_700_000_000)
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v0=#{V1}", "whsec_test_secret", now: 1_700_000_000), "v0 is not v1"
    refute Facet::Webhook.stripe_valid?(BODY, "v1=#{V1}", "whsec_test_secret", now: 1_700_000_000), "no timestamp"
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000000,t=1700000000,v1=#{V1}", "whsec_test_secret", now: 1_700_000_000)
    refute Facet::Webhook.stripe_valid?(BODY, nil, "whsec_test_secret", now: 1_700_000_000)
    refute Facet::Webhook.stripe_valid?(BODY, "t=1700000000,v1=#{V1}", "", now: 1_700_000_000), "no secret"
    refute Facet::Webhook.stripe_valid?(BODY, "garbage", "whsec_test_secret")
  end

  def test_github_signature_documented_example
    sig = "sha256=757107ea0eb2509fc211221cce984b8a37570b6d7586c22c46f4379c8b043e17"
    assert Facet::Webhook.github_valid?("Hello, World!", sig, "It's a Secret to Everybody")
    refute Facet::Webhook.github_valid?("Hello, World?", sig, "It's a Secret to Everybody")
    refute Facet::Webhook.github_valid?("Hello, World!", sig.sub("sha256=", "sha1="), "It's a Secret to Everybody")
    refute Facet::Webhook.github_valid?("Hello, World!", sig.delete_prefix("sha256="), "It's a Secret to Everybody")
    refute Facet::Webhook.github_valid?("Hello, World!", nil, "It's a Secret to Everybody")
  end

  def test_generic_hmac
    assert Facet::Webhook.hmac_valid?("shpss", "{\"a\":1}", "izHHT/+BTdk+hYqCeTleJqTG0no7sCTO4rIZEi9fnxs=", encoding: "base64")
    assert Facet::Webhook.hmac_valid?("shpss", "{\"a\":1}", "izHHT_-BTdk-hYqCeTleJqTG0no7sCTO4rIZEi9fnxs", encoding: "base64url")
    refute Facet::Webhook.hmac_valid?("shpss", "{\"a\":2}", "izHHT/+BTdk+hYqCeTleJqTG0no7sCTO4rIZEi9fnxs=", encoding: "base64")
    assert Facet::Webhook.hmac_valid?("k", "body", "a2282e7648e8caf7d224d6531dcd95c2808a5d89", algorithm: "sha1")
    assert Facet::Webhook.signed_payload_valid?("k", "body",
                                                "d9eeeef9d365f8e667fedc36d584147e86f99aa1a8866522033f8cf06fb68daf66d0ccbf2678bdbb43fbd9ead8876ae82a133b34846341399c60d426c1b6cc7e",
                                                "1700000000", "sha512", "hex", "", "{timestamp}.{body}", 300, 1_700_000_200, true)
    refute Facet::Webhook.signed_payload_valid?("k", "body",
                                                "d9eeeef9d365f8e667fedc36d584147e86f99aa1a8866522033f8cf06fb68daf66d0ccbf2678bdbb43fbd9ead8876ae82a133b34846341399c60d426c1b6cc7e",
                                                "1700000000", "sha512", "hex", "", "{timestamp}.{body}", 300, 1_700_000_400, true)
    refute Facet::Webhook.signed_payload_valid?("k", "body", "x", "abc", "sha256", "hex", "", "{timestamp}.{body}", 300, 0, true)
  end

  # Found by the fuzzer: header bytes that are not UTF-8 raised
  # ArgumentError; a body with a backslash went through String#sub's
  # escapes. Both are plain bytes now.
  def test_raw_bytes
    refute Facet::Webhook.hmac_valid?("k", "body", "sha256=\xff\xfe".b, prefix: "sha256=")
    refute Facet::Webhook.stripe_valid?("body", "t=1700000000,v1=\xff,\xc3".b, "k", now: 1_700_000_000)
    refute Facet::Webhook.github_valid?("body", "\xe2\x82".b, "k")
    body = "a\\0b\xff".b
    assert Facet::Webhook.signed_payload_valid?("k", body, "ee5ebaed2c80da99bb723cc6e6a3d9c9c34bfe41a2ba1025be1c4d5b6174d276",
                                                "1700000000", "sha256", "hex", "", "{timestamp}.{body}", 300, 1_700_000_000, true)
  end
end
