# Security

Facet implements in Ruby (compiled to C by Spinel) much that other
frameworks take from libraries: the HTTP/1.1 and WebSocket servers, JSON,
AES-GCM, bcrypt, SHA-2, X25519, a TLS 1.3 client with X.509 verification,
the PostgreSQL and MySQL wire protocols. This page is the threat model, the
secure defaults, and how each class of attack is handled. Regression tests
for every fix are in `test/security_feature_test.rb` (black box, against
`test/security/app.rb`) and `test/unit/security_test.rb`.

## Threat model

**Assets**: the users' sessions and accounts, the application's data (its
database), its secrets (`SECRET_KEY_BASE`, the credentials master key,
database and SMTP passwords), and the availability of the service.

**Attackers**, from most to least likely:

1. *Anonymous remote clients* who send arbitrary bytes to the HTTP and
   WebSocket port: malformed or hostile requests, floods, slow clients.
2. *Hostile web pages* visited by a logged-in user (CSRF, cross-site
   WebSocket hijacking, clickjacking, XS-leaks, CORS abuse).
3. *Authenticated users* who try to reach other users' data or escalate
   (mass assignment, IDOR through unscoped queries, injection through
   parameters that reach SQL, HTML or headers).
4. *Network attackers* between the app and the services it calls
   (database, SMTP, outbound HTTPS): downgrade, credential theft,
   truncation. Between the browser and the app TLS is a reverse proxy's
   job; Facet must then trust only that proxy.
5. *Hostile upstream servers*: a URL the app fetches, a compromised
   database or mail server answering with crafted protocol messages.

**Out of scope**: an attacker with code execution on the host or write
access to the binary, its configuration or its environment; side channels
on shared hardware beyond constant-time comparison of secrets (the
portable AES fallback used off macOS is table based).

**Trust boundaries**: the listening socket (everything that crosses it is
hostile), the reverse proxy (trusted only with `FACET_TRUST_PROXY=1`),
outbound sockets (hostile), the C fragments (`ffi_source`), which are
memory-unsafe and must check every length they are given.

## Secure defaults

| Area | Default |
|---|---|
| Secrets | `SECRET_KEY_BASE`, else `credentials[:secret_key_base]`; no public fallback outside `FACET_ENV=test` (see below) |
| Sessions | AES-256-GCM encrypted cookie, HttpOnly, SameSite=Lax, key from HKDF-SHA256, cookie name bound as associated data |

## Classes of attack and how they are handled

### Secrets and key derivation

`Facet.secret` is `SECRET_KEY_BASE` (or `FACET_SECRET`), else
`credentials[:secret_key_base]`. Without either:

* `FACET_ENV=test`: a fixed test secret.
* `FACET_ENV=development`: a random secret kept in
  `tmp/development_secret.txt` (mode 600), as Rails does.
* anything else, an unset `FACET_ENV` included: a random secret made once
  in the master before the workers fork, with a warning in the log.
  (Earlier versions used the public development secret whenever
  `FACET_ENV` was not exactly `production`, so a binary started without
  it had forgeable sessions.) A `SECRET_KEY_BASE` shorter than 32 bytes
  is logged as a warning.
