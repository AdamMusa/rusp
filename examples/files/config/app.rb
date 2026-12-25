# Runs before your models and controllers load.
require_relative "../../../lib/rusp/net/http_client"   # Rusp::HTTP (outbound requests)

# Sessions live in an encrypted cookie; this one expires after two weeks
# of inactivity (RUSP_SESSION_EXPIRE_AFTER overrides).
Rusp.session_options expire_after: ENV["RUSP_SESSION_EXPIRE_AFTER"] ? nil : 14 * 86_400
Rusp.content_security_policy "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'"

# Attachments on disk here; `also:` compiles the S3, Google Cloud Storage
# and Azure integrations and the mirror service in, so RUSP_STORAGE_SERVICE
# picks one at run time (test/http_feature_test.rb runs a server on S3,
# test/storage_services_feature_test.rb on GCS, Azure and a mirror).
Rusp.storage_service :disk, also: [:s3, :gcs, :azure, :mirror]

# Broadcasts also go through the database, so a second server on the same
# database delivers them too (test/http_feature_test.rb runs one).
Rusp.cable_adapter :database, polling_interval: 0.05

# Direct uploads: the browser PUTs files to storage (the disk service here,
# the bucket with RUSP_STORAGE_SERVICE=s3); forms carry signed blob ids.
Rusp.direct_uploads max_size: 1_000_000
