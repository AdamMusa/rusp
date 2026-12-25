# facet-azure: Azure Blob Storage

Azure Blob Storage as a `Facet::Storage` service. Requests are signed with
Shared Key, and service SAS URLs are used for downloads and direct uploads.

```ruby
# config/app.rb
Facet.storage_service :azure
```

```
AZURE_STORAGE_ACCOUNT=myaccount  AZURE_STORAGE_ACCESS_KEY=<base64>  AZURE_STORAGE_CONTAINER=uploads
# or AZURE_STORAGE_CONNECTION_STRING="DefaultEndpointsProtocol=https;AccountName=...;AccountKey=...;EndpointSuffix=core.windows.net"
AZURE_STORAGE_ENDPOINT=http://127.0.0.1:10000/devstoreaccount1   (Azurite, sovereign clouds)   AZURE_STORAGE_PREFIX=uploads/
```

* **Requests.** Put Blob (BlockBlob), Get Blob, Get Blob Properties and
  Delete Blob, with `x-ms-version: 2022-11-02` and Shared Key (HMAC-SHA256
  of the canonical string under the account key).
* **Blob URLs.** They redirect to a read-only service SAS (`sp=r`) that
  sets the response's disposition and type (`rscd`, `rsct`).
* **Direct uploads.** The browser gets a create-only SAS (`sp=c`) and
  sends `x-ms-blob-type: BlockBlob`. Each upload gets a random key. The
  container needs a CORS rule for `PUT`.
* **Direct use.** `Facet::Azure.put/get/head?/delete/sas_url`.

The account key is never sent or logged. Every call blocks the calling
worker for one round trip.

Tests:

* `test/azure_feature_test.rb` runs `test/client.rb` against
  `test/fake_azure.rb`, which rebuilds and checks every Shared Key string
  to sign and every SAS.
* `test/storage_services_feature_test.rb` (core) runs `examples/files` on
  Azure.

Files: `azure.rb` (the client), `service.rb` (the `Facet::StorageService`,
registered as `azure`).
