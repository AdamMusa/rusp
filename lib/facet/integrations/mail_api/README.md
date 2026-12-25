# facet-mail_api

Helpers the `mail_*` delivery integrations share: options and environment
variables (`MailAPI.setting`), address lists, and the authenticated POST.
Nothing turns this integration on by itself. It is loaded as a dependency
(`depends mail_api` in their manifests).
