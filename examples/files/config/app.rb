# Runs before your models and controllers load.
require_relative "../../../lib/facet/net/http_client"   # Facet::HTTP (outbound requests)

# Sessions live in an encrypted cookie; this one expires after two weeks
# of inactivity (FACET_SESSION_EXPIRE_AFTER overrides).
Facet.session_options expire_after: ENV["FACET_SESSION_EXPIRE_AFTER"] ? nil : 14 * 86_400
Facet.content_security_policy "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'"

# Attachments on disk here; `also:` compiles the S3, Google Cloud Storage
# and Azure integrations and the mirror service in, so FACET_STORAGE_SERVICE
# picks one at run time (test/http_feature_test.rb runs a server on S3,
# test/storage_services_feature_test.rb on GCS, Azure and a mirror).
Facet.storage_service :disk, also: [:s3, :gcs, :azure, :mirror]

# Broadcasts also go through the database, so a second server on the same
# database delivers them too (test/http_feature_test.rb runs one).
Facet.cable_adapter :database, polling_interval: 0.05

# Direct uploads: the browser PUTs files to storage (the disk service here,
# the bucket with FACET_STORAGE_SERVICE=s3); forms carry signed blob ids.
Facet.direct_uploads max_size: 1_000_000
