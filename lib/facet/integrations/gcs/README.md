# facet-gcs: Google Cloud Storage

Google Cloud Storage as a `Facet::Storage` service. It uses the XML API
with OAuth 2.0 bearer tokens and V4 signed URLs (GOOG4-RSA-SHA256) for
downloads and direct uploads.

```ruby
# config/app.rb
Facet.storage_service :gcs
```

```
GCS_BUCKET=my-app-uploads
GOOGLE_APPLICATION_CREDENTIALS=/etc/keys/sa.json   # or GCS_CREDENTIALS=<path>, or GCS_CREDENTIALS_JSON='{...}'
                                                   # none: the GCE / Cloud Run / GKE metadata server
GCS_PREFIX=uploads/        GCS_ENDPOINT=http://127.0.0.1:4443 (emulators)        GCS_SCOPE=...
```

* **Service-account keys.** Facet signs an RS256 JWT with the key and
  trades it at the key's `token_uri` for an access token (RFC 7523). The
  token is cached per process and fetched again a minute before it
  expires.
* **Metadata server.** Without a key, the token comes from
  `GCE_METADATA_HOST` (default `metadata.google.internal`), and signed
  URLs are signed through IAM `signBlob`. The account needs
  `roles/iam.serviceAccountTokenCreator` on itself.
* **Signed URLs.** The app's blob URLs redirect to a V4 signed GET URL that
  carries the disposition and type. These URLs are cached for the minute
  they are made in, so a busy blob costs one RSA signature a minute
  (`Facet::RSA`, timing-safe C, about 5 ms for a 2048-bit key).
* **Direct uploads.** The browser gets a signed, create-only PUT: the
  signature covers `Content-Type` and `x-goog-if-generation-match: 0`.
  Each upload gets a random object key. The bucket needs a CORS rule for
  `PUT` with those headers.
* **Direct use.** `Facet::GCS.put/get/head?/delete/signed_url` and
  `Facet::GoogleAuth.access_token/sign/client_email`.

Every call blocks the calling worker for one HTTPS round trip.

Tests:

* `test/gcs_feature_test.rb` runs a Spinel-compiled client (`test/client.rb`)
  against the fakes in `test/fake_google.rb`. The fakes verify the JWT
  (RS256 signature and claims), the bearer tokens, every signed URL
  (rebuilt and verified with the public key), the metadata header and
  `signBlob`.
* `test/storage_services_feature_test.rb` (core) runs `examples/files` on GCS.
* The `gcp_key` target of `test/fuzz/parsers.rb` fuzzes the key-file and
  RSA key parsers under ASan and UBSan.

Files: `google_auth.rb` (credentials), `gcs.rb` (the client),
`service.rb` (the `Facet::StorageService`, registered as `gcs`).
