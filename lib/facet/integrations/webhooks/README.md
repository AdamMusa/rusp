# facet-webhooks: incoming webhook signatures

Signature checks for incoming webhooks. All comparisons are constant-time,
and nothing is logged.

```ruby
Facet::Webhook.verify_stripe(request, ENV["STRIPE_WEBHOOK_SECRET"].to_s)   # Stripe-Signature: t=...,v1=... (300 s tolerance)
Facet::Webhook.verify_github(request, ENV["GITHUB_WEBHOOK_SECRET"].to_s)   # X-Hub-Signature-256: sha256=<hex>
Facet::Webhook.verify_hmac(request, secret, header: "X-Signature", algorithm: "sha256", encoding: "base64",
                           prefix: "", timestamp_header: nil, template: "{body}", tolerance: 300)
```

String versions for jobs and tests: `stripe_valid?`, `github_valid?`,
`hmac_valid?`, `signed_payload_valid?`. The details are in
[docs/app-services.md](../../../../docs/app-services.md).

Tests:

* `test/unit/webhook_verify_test.rb` uses GitHub's documented example and
  HMACs made by OpenSSL.
* `test/integrations_feature_test.rb` (core) checks the presets black-box.
* The `webhook` target of `test/fuzz/parsers.rb` fuzzes the header parsing.
