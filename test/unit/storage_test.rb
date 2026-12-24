# Facet::S3's AWS Signature Version 4 against the examples in Amazon's
# S3 documentation (header authentication and presigned URLs).
class StorageS3Test < Facet::TestCase
  SECRET = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
  ACCESS = "AKIAIOSFODNN7EXAMPLE"

  def test_sigv4_get_object_example
    h = Facet::Params.table
    h["range"] = "bytes=0-9"
    empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    auth = Facet::S3.authorization("GET", "examplebucket.s3.amazonaws.com", "/test.txt", "", h, empty,
                                   "20130524T000000Z", "us-east-1", ACCESS, SECRET)
    assert_equal "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, " \
                 "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, " \
                 "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41", auth
  end

  def test_sigv4_put_object_example
    h = Facet::Params.table
    h["date"] = "Fri, 24 May 2013 00:00:00 GMT"
    h["x-amz-storage-class"] = "REDUCED_REDUNDANCY"
    body = "Welcome to Amazon S3."
    auth = Facet::S3.authorization("PUT", "examplebucket.s3.amazonaws.com", "/test%24file.text", "", h,
                                   Digest::SHA256.hexdigest(body), "20130524T000000Z", "us-east-1", ACCESS, SECRET)
    assert_match "Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd", auth
  end

  def test_presigned_url_example
    ENV["S3_BUCKET"] = "examplebucket"
    ENV["S3_REGION"] = "us-east-1"
    ENV["S3_ACCESS_KEY_ID"] = ACCESS
    ENV["S3_SECRET_ACCESS_KEY"] = SECRET
    url = Facet::S3.presigned_url("test.txt", 86_400, now: Time.utc(2013, 5, 24, 0, 0, 0))
    assert_equal "https://examplebucket.s3.us-east-1.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256", url.split("&").first
    ENV["S3_ENDPOINT"] = "https://s3.amazonaws.com"
    url = Facet::S3.presigned_url("test.txt", 86_400, now: Time.utc(2013, 5, 24, 0, 0, 0))
    assert_equal "https://examplebucket.s3.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256&" \
                 "X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request&" \
                 "X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host&" \
                 "X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404", url
    ENV["S3_FORCE_PATH_STYLE"] = "1"
    ENV["S3_ENDPOINT"] = "http://127.0.0.1:9000"
    assert_equal ["http", "127.0.0.1:9000", "/examplebucket/a%20b/c.txt"], Facet::S3.locate("a b/c.txt")
  ensure
    %w[S3_BUCKET S3_REGION S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY S3_ENDPOINT S3_FORCE_PATH_STYLE].each { |k| ENV.delete(k) }
  end
end
