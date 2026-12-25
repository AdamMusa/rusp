# facet-mail_resend: Resend

Resend as a mail delivery method (Action Mailer's `delivery_method`).

```ruby
# config/app.rb
Facet.mail_delivery :resend                          # RESEND_API_KEY, RESEND_API_BASE
```

* **Registration.** The delivery method is registered with
  `Facet.register_delivery_method`. FACET_MAIL_DELIVERY picks among the
  compiled-in methods at run time. Options given to `Facet.mail_delivery`
  win over the environment.
* **Blocking.** A delivery is one HTTPS request (30 s timeout) that blocks
  the worker running it. `deliver_later` runs it in the job runner, with
  retries.
* **Errors.** They name the provider, the HTTP status and the start of the
  provider's answer, never the key.
* **Tests.** `test/integrations_feature_test.rb` (core) checks against a
  fake API what this provider receives (credentials and, for SES, the
  recomputed SigV4 signature) and runs the webhooks.
* **Docs.** [docs/views-and-frontend.md](../../../../docs/views-and-frontend.md)
  (mail).
