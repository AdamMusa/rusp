# rusp-mail_sendgrid: SendGrid

SendGrid as a mail delivery method (Action Mailer's `delivery_method`).
It also provides the provider's inbound email webhook for mailboxes.

```ruby
# config/app.rb
Rusp.mail_delivery :sendgrid                        # SENDGRID_API_KEY, SENDGRID_API_BASE
Rusp.mailbox_ingress :sendgrid      # POST /rusp/mailbox/sendgrid/inbound_emails (HTTP Basic; SENDGRID_INBOUND_PUBLIC_KEY: ECDSA)
```

* **Registration.** The delivery method is registered with
  `Rusp.register_delivery_method`. RUSP_MAIL_DELIVERY picks among the
  compiled-in methods at run time. Options given to `Rusp.mail_delivery`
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
