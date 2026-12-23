# Facet::I18n -- translations and localized dates/numbers.
#
#   # config/locales/fr.yml
#   fr:
#     posts:
#       created: "Article « %{title} » créé"
#     inbox:
#       one: "1 message"
#       other: "%{count} messages"
#
#   t("posts.created", title: @post.title)     # in views and controllers
#   t(".title")                                # lazy: posts.index.title in posts/index
#   t("inbox", count: 3)                       # pluralization
#   l(post.created_at, format: :long)          # localized time
#   Facet.with_locale(:fr) { ... }             # a block in another locale
#   self.locale = params[:locale]              # in a controller (this request)
#
# `facet build` flattens config/locales/*.yml into one String => String
# table compiled into the binary (YAML is never parsed at run time).
# Lookup order: the locale, its language ("pt" for "pt-BR"), the default
# locale, then Facet's built-in English defaults (date/time/number formats,
# distance_in_words). A missing key renders as a visible marker.
module Facet
  module I18n
    TABLE = Params.table
    LOCALES = []
    $facet_locale = ""
    $facet_block_locale = ""
    $facet_default_locale = "en"

    #: (Hash[String, String]) -> void
    def self.load_table(h)
      h.each { |k, v| store(k, v) }
    end

    #: (String, String) -> void
    def self.store(key, value)
      TABLE[key] = value
      dot = key.index(".")
      loc = dot ? key[0, dot].to_s : key
      LOCALES << loc unless LOCALES.include?(loc)
    end

    def self.available_locales
      LOCALES
    end

    def self.default_locale
      $facet_default_locale
    end

    def self.default_locale=(l)
      $facet_default_locale = l.to_s
    end

    # The process-wide current locale (the default unless set). Prefer
    # `Facet.with_locale` or a controller's `self.locale =`, which do not
    # leak into the next request.
    def self.locale
      b = $facet_block_locale
      return b unless b.empty?
      l = $facet_locale
      l.empty? ? $facet_default_locale : l
    end

    def self.locale=(l)
      $facet_locale = l.nil? ? "" : l.to_s
    end

    # The locale of an enclosing with_locale block ("" outside one); it
    # wins over a request's locale.
    def self.block_locale
      $facet_block_locale
    end

    def self.with_locale(l)
      prev = $facet_block_locale
      $facet_block_locale = l.nil? ? "" : l.to_s
      begin
        yield
      ensure
        $facet_block_locale = prev
      end
    end

    # "pt-BR" -> ["pt-BR", "pt", <default>, "en"]
    def self.chain(locale)
      list = [locale]
      dash = locale.index("-") || locale.index("_")
      list << locale[0, dash].to_s if dash
      d = $facet_default_locale
      list << d unless list.include?(d)
      list << "en" unless list.include?("en")
      list
    end

    # The raw string for `key`, following the fallback chain; nil if none.
    #: (String, String) -> String?
    def self.lookup(locale, key)
      chain(locale).each do |l|
        v = TABLE[l + "." + key]
        return v if v
      end
      nil
    end

    def self.exists?(key, locale = nil)
      !lookup((locale || self.locale).to_s, key.to_s).nil?
    end

    # The plural category for a count: "zero"/"one"/"other" (CLDR rules for
    # the languages that differ from English in the simple cases).
    def self.plural_key(locale, count)
      lang = locale.split("-").first.to_s
      if %w[fr pt].include?(lang)
        count == 0 || count == 1 ? "one" : "other"
      elsif %w[ja zh ko vi th id ms].include?(lang)
        "other"
      else
        count == 1 ? "one" : "other"
      end
    end

    # Translates; nil when the key is missing everywhere (callers choose the
    # marker). `count:` picks a plural form, other options interpolate
    # `%{name}`. `default:` is used when the key is missing.
    def self.translate_or_nil(key, opts)
      loc = (opts[:locale] || locale).to_s
      k = key.to_s
      sc = opts[:scope]
      k = sc.to_s.tr("/", ".") + "." + k if sc
      cnt = opts[:count]
      str = nil
      if cnt
        # the first locale of the chain that has the key decides every form
        c = cnt.to_i
        chain(loc).each do |l|
          base = l + "." + k
          next unless TABLE.key?(base + ".other") || TABLE.key?(base + ".one") || TABLE.key?(base + ".zero")
          str = TABLE[base + ".zero"] if c == 0
          str ||= TABLE[base + "." + plural_key(l, c)] || TABLE[base + ".other"]
          break
        end
      end
      str ||= lookup(loc, k)
      if str.nil?
        d = opts[:default]
        return nil if d.nil?
        ds = d.to_s
        # default: :"other.key" looks up another key
        str = d.is_a?(Symbol) ? (lookup(loc, ds) || ds) : ds
      end
      interpolate(str, opts)
    end

    # "%{name}" -> the option's value (to_s); a name no option has stays as
    # written. One byte scan (a name is letters, digits, "_" or non-ASCII,
    # as /%\{(\w+)\}/ reads it for names an option can have).
    def self.interpolate(str, opts)
      pos = str.byteindex("%{", 0)
      return str if pos.nil?
      n = str.bytesize
      out = String.new(capacity: n + 16)
      out.force_encoding(str.encoding)
      i = 0
      while pos
        j = pos + 2
        while j < n
          c = str.getbyte(j).to_i
          break unless (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95 || c >= 128
          j += 1
        end
        if j > pos + 2 && j < n && str.getbyte(j) == 125 # "}"
          name = str.byteslice(pos + 2, j - pos - 2).to_s.force_encoding(str.encoding)
          v = nil
          opts.each { |k, x| v = x if k.to_s == name } # (no Symbol made from the name)
          out << str.byteslice(i, pos - i).to_s
          out << (v.nil? ? str.byteslice(pos, j + 1 - pos).to_s : v.to_s)
          i = j + 1
          pos = str.byteindex("%{", i)
        else
          pos = str.byteindex("%{", pos + 1)
        end
      end
      out << str.byteslice(i, n - i).to_s
      out
    end

    def self.t(key, **opts)
      v = translate_or_nil(key, opts)
      return v if v
      "translation missing: #{(opts[:locale] || locale)}.#{key}"
    end

    def self.translate(key, **opts)
      t(key, **opts)
    end

    # Localizes a Time (or a "YYYY-MM-DD[ HH:MM:SS]" string, as records store
    # them). Date-only values use date.formats, times time.formats; a
    # format containing % is used as is.
    def self.l(value, format: :default, locale: nil)
      loc = (locale || self.locale).to_s
      tm = Facet.to_time(value)
      return "" if tm.nil?
      date_only = !value.is_a?(Time) && !value.to_s.match?(/\d:\d/)
      f = format.to_s
      unless f.include?("%")
        f = lookup(loc, (date_only ? "date.formats." : "time.formats.") + f) || lookup(loc, "time.formats.default").to_s
      end
      strftime(tm, f, loc)
    end

    def self.localize(value, format: :default, locale: nil)
      l(value, format: format, locale: locale)
    end

    # strftime with the names (%B %b %A %a %p) taken from the locale.
    def self.strftime(tm, fmt, loc)
      fmt.gsub(/%[-_0^#]?[a-zA-Z%]/) do |d|
        c = d[d.length - 1].to_s
        if c == "B" then lookup(loc, "date.month_names.#{tm.month}") || tm.strftime(d)
        elsif c == "b" then lookup(loc, "date.abbr_month_names.#{tm.month}") || tm.strftime(d)
        elsif c == "A" then lookup(loc, "date.day_names.#{tm.wday}") || tm.strftime(d)
        elsif c == "a" then lookup(loc, "date.abbr_day_names.#{tm.wday}") || tm.strftime(d)
        elsif c == "p" then lookup(loc, tm.hour < 12 ? "time.am" : "time.pm") || tm.strftime(d)
        else tm.strftime(d)
        end
      end
    end
  end

  def self.with_locale(l, &block)
    I18n.with_locale(l, &block)
  end

  # Time, epoch Integer, or "2026-12-22 10:00:00" / "2026-12-22" -> Time (UTC).
  def self.to_time(v)
    return v if v.is_a?(Time)
    return Time.at(v).utc if v.is_a?(Integer)
    m = v.to_s.match(/(\d{4})-(\d\d)-(\d\d)(?:[ T](\d\d):(\d\d)(?::(\d\d))?)?/)
    return nil unless m
    Time.utc(m[1].to_i, m[2].to_i, m[3].to_i, m[4].to_i, m[5].to_i, m[6].to_i)
  end

  # Built-in English defaults (as rails-i18n's en.yml); an app's
  # config/locales override any of them.
  I18n.load_table({
    "en.date.formats.default" => "%Y-%m-%d", "en.date.formats.short" => "%b %-d", "en.date.formats.long" => "%B %-d, %Y",
    "en.time.formats.default" => "%a, %d %b %Y %H:%M:%S %z", "en.time.formats.short" => "%d %b %H:%M",
    "en.time.formats.long" => "%B %d, %Y %H:%M", "en.time.am" => "am", "en.time.pm" => "pm",
    "en.date.day_names.0" => "Sunday", "en.date.day_names.1" => "Monday", "en.date.day_names.2" => "Tuesday",
    "en.date.day_names.3" => "Wednesday", "en.date.day_names.4" => "Thursday", "en.date.day_names.5" => "Friday",
    "en.date.day_names.6" => "Saturday",
    "en.date.abbr_day_names.0" => "Sun", "en.date.abbr_day_names.1" => "Mon", "en.date.abbr_day_names.2" => "Tue",
    "en.date.abbr_day_names.3" => "Wed", "en.date.abbr_day_names.4" => "Thu", "en.date.abbr_day_names.5" => "Fri",
    "en.date.abbr_day_names.6" => "Sat",
    "en.date.month_names.1" => "January", "en.date.month_names.2" => "February", "en.date.month_names.3" => "March",
    "en.date.month_names.4" => "April", "en.date.month_names.5" => "May", "en.date.month_names.6" => "June",
    "en.date.month_names.7" => "July", "en.date.month_names.8" => "August", "en.date.month_names.9" => "September",
    "en.date.month_names.10" => "October", "en.date.month_names.11" => "November", "en.date.month_names.12" => "December",
    "en.date.abbr_month_names.1" => "Jan", "en.date.abbr_month_names.2" => "Feb", "en.date.abbr_month_names.3" => "Mar",
    "en.date.abbr_month_names.4" => "Apr", "en.date.abbr_month_names.5" => "May", "en.date.abbr_month_names.6" => "Jun",
    "en.date.abbr_month_names.7" => "Jul", "en.date.abbr_month_names.8" => "Aug", "en.date.abbr_month_names.9" => "Sep",
    "en.date.abbr_month_names.10" => "Oct", "en.date.abbr_month_names.11" => "Nov", "en.date.abbr_month_names.12" => "Dec",
    "en.number.format.separator" => ".", "en.number.format.delimiter" => ",",
    "en.number.currency.format.unit" => "$", "en.number.currency.format.format" => "%u%n",
    "en.number.currency.format.negative_format" => "-%u%n",
    "en.number.currency.format.separator" => ".", "en.number.currency.format.delimiter" => ",",
    "en.number.currency.format.precision" => "2",
    "en.number.human.storage_units.format" => "%n %u",
    "en.number.human.storage_units.units.byte.one" => "Byte", "en.number.human.storage_units.units.byte.other" => "Bytes",
    "en.number.human.storage_units.units.kb" => "KB", "en.number.human.storage_units.units.mb" => "MB",
    "en.number.human.storage_units.units.gb" => "GB", "en.number.human.storage_units.units.tb" => "TB",
    "en.number.human.storage_units.units.pb" => "PB",
    "en.datetime.distance_in_words.half_a_minute" => "half a minute",
    "en.datetime.distance_in_words.less_than_x_seconds.one" => "less than 1 second",
    "en.datetime.distance_in_words.less_than_x_seconds.other" => "less than %{count} seconds",
    "en.datetime.distance_in_words.x_seconds.one" => "1 second",
    "en.datetime.distance_in_words.x_seconds.other" => "%{count} seconds",
    "en.datetime.distance_in_words.less_than_x_minutes.one" => "less than a minute",
    "en.datetime.distance_in_words.less_than_x_minutes.other" => "less than %{count} minutes",
    "en.datetime.distance_in_words.x_minutes.one" => "1 minute",
    "en.datetime.distance_in_words.x_minutes.other" => "%{count} minutes",
    "en.datetime.distance_in_words.about_x_hours.one" => "about 1 hour",
    "en.datetime.distance_in_words.about_x_hours.other" => "about %{count} hours",
    "en.datetime.distance_in_words.x_days.one" => "1 day", "en.datetime.distance_in_words.x_days.other" => "%{count} days",
    "en.datetime.distance_in_words.about_x_months.one" => "about 1 month",
    "en.datetime.distance_in_words.about_x_months.other" => "about %{count} months",
    "en.datetime.distance_in_words.x_months.one" => "1 month",
    "en.datetime.distance_in_words.x_months.other" => "%{count} months",
    "en.datetime.distance_in_words.about_x_years.one" => "about 1 year",
    "en.datetime.distance_in_words.about_x_years.other" => "about %{count} years",
    "en.datetime.distance_in_words.over_x_years.one" => "over 1 year",
    "en.datetime.distance_in_words.over_x_years.other" => "over %{count} years",
    "en.datetime.distance_in_words.almost_x_years.one" => "almost 1 year",
    "en.datetime.distance_in_words.almost_x_years.other" => "almost %{count} years",
    "en.views.pagination.previous" => "‹ Prev", "en.views.pagination.next" => "Next ›",
    "en.views.pagination.truncate" => "…",
    "en.helpers.submit.create" => "Create %{model}", "en.helpers.submit.update" => "Update %{model}",
    "en.helpers.select.prompt" => "Please select"
  })
end

# Rails-style top-level entry point: I18n.t, I18n.l, I18n.locale.
module I18n
  def self.t(key, **opts);          Facet::I18n.t(key, **opts); end
  def self.translate(key, **opts);  Facet::I18n.t(key, **opts); end
  def self.l(v, format: :default, locale: nil); Facet::I18n.l(v, format: format, locale: locale); end
  def self.locale;                  Facet::I18n.locale; end
  def self.locale=(l);              Facet::I18n.locale = l; end
  def self.default_locale;          Facet::I18n.default_locale; end
  def self.default_locale=(l);      Facet::I18n.default_locale = l; end
  def self.available_locales;       Facet::I18n.available_locales; end
  def self.exists?(key, locale = nil); Facet::I18n.exists?(key, locale); end
  def self.with_locale(l, &block);  Facet::I18n.with_locale(l, &block); end
end
