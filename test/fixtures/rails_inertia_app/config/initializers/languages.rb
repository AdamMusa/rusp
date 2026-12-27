# Pages speak English and French.
Rails.application.config.i18n.available_locales = %i[en fr]
Rails.application.config.i18n.default_locale = :en
Rails.application.config.i18n.load_path += Dir[Rails.root.join("extra/locales/*.yml")]
