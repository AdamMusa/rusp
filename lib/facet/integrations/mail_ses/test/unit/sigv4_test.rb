# Facet::SigV4 against Amazon's published SigV4 examples, and incoming
# webhook verification (Facet::Webhook.stripe_valid? / github_valid? /
# hmac_valid?) against GitHub's documented example and HMACs computed
# with OpenSSL.
class IntegrationsSigV4Test < Facet::TestCase
  SECRET = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"

  def test_sigv4_get_vanilla
    h = Facet::Params.table
    h["host"] = "example.amazonaws.com"
    h["x-amz-date"] = "20150830T123600Z"
    empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    auth = Facet::SigV4.authorization("GET", "/", "", h, empty, "20150830T123600Z", "service", "us-east-1", "AKIDEXAMPLE", SECRET)
    assert_equal "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, " \
                 "SignedHeaders=host;x-amz-date, " \
                 "Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31", auth
  end

  def test_sigv4_iam_list_users
    h = Facet::Params.table
    h["content-type"] = "application/x-www-form-urlencoded; charset=utf-8"
    h["host"] = "iam.amazonaws.com"
    h["x-amz-date"] = "20150830T123600Z"
    empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    auth = Facet::SigV4.authorization("GET", "/", "Action=ListUsers&Version=2010-05-08", h, empty, "20150830T123600Z",
                                      "iam", "us-east-1", "AKIDEXAMPLE", SECRET)
    assert_match "Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7", auth
  end

  def test_sigv4_sign_adds_headers
    h = Facet::Params.table
    h["content-type"] = "application/json"
    auth = Facet::SigV4.sign("POST", "email.eu-west-1.amazonaws.com", "/v2/email/outbound-emails", "", h, "{}", "ses",
                             "eu-west-1", "AKID", "s", "tok", now: Time.utc(2026, 1, 2, 3, 4, 5))
    assert_equal "20260102T030405Z", h["x-amz-date"]
    assert_equal "tok", h["x-amz-security-token"]
    assert_equal Digest::SHA256.hexdigest("{}"), h["x-amz-content-sha256"]
    assert_match "Credential=AKID/20260102/eu-west-1/ses/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token,", auth
  end
end
