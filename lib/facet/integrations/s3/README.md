# facet-s3: Amazon S3 and S3-compatible storage

Amazon S3, Cloudflare R2, MinIO, Backblaze B2, DigitalOcean Spaces, Wasabi
and Ceph, as a `Facet::Storage` service. Requests are signed with SigV4,
and presigned URLs are used for downloads and for direct uploads that are
bound to the file's SHA-256.

```ruby
Facet.storage_service :s3            # config/app.rb
```

```
S3_BUCKET  S3_REGION  S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY (or AWS_*)  S3_ENDPOINT  S3_FORCE_PATH_STYLE=1  S3_PREFIX
```

Tests:

* `test/unit/s3_test.rb` checks SigV4 against Amazon's published examples.
* `test/http_feature_test.rb` (core) runs `examples/files` against a fake
  S3 that checks every signature.

Docs: [docs/http-and-files.md](../../../../docs/http-and-files.md#s3-and-s3-compatible-storage).
Files: `s3.rb` (the client), `service.rb` (registered as `s3`).
