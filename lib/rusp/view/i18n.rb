# Rusp::I18n -- translations and localized dates/numbers.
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
#   Rusp.with_locale(:fr) { ... }             # a block in another locale
#   self.locale = params[:locale]              # in a controller (this request)
#
# `rusp build` flattens config/locales/*.yml into one String => String
# table compiled into the binary (YAML is never parsed at run time).
# Lookup order: the locale, its language ("pt" for "pt-BR"), the default
# locale, then Rusp's built-in English defaults (date/time/number formats,
# distance_in_words). A missing key renders as a visible marker.
module Rusp
  module I18n
    TABLE = Params.table
    LOCALES = []
    $rusp_locale = ""
    $rusp_block_locale = ""
    $rusp_default_locale = "en"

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

    # The locales of the loaded files, or the list the app set
    # (I18n.available_locales = %i[en fr]).
    AVAILABLE = [""]
    AVAILABLE.clear

    def self.available_locales
      AVAILABLE.empty? ? LOCALES : AVAILABLE
    end

    def self.available_locales=(list)
      AVAILABLE.clear
      list.each { |l| AVAILABLE << l.to_s }
    end

    def self.default_locale
      $rusp_default_locale
    end

    def self.default_locale=(l)
      $rusp_default_locale = l.to_s
    end

    # The process-wide current locale (the default unless set). Prefer
    # `Rusp.with_locale` or a controller's `self.locale =`, which do not
    # leak into the next request.
    def self.locale
      b = $rusp_block_locale
      return b unless b.empty?
      l = $rusp_locale
      l.empty? ? $rusp_default_locale : l
    end

    def self.locale=(l)
      $rusp_locale = l.nil? ? "" : l.to_s
    end

    # The locale of an enclosing with_locale block ("" outside one); it
    # wins over a request's locale.
    def self.block_locale
      $rusp_block_locale
    end

    def self.with_locale(l)
      prev = $rusp_block_locale
      $rusp_block_locale = l.nil? ? "" : l.to_s
      begin
        yield
      ensure
        $rusp_block_locale = prev
      end
    end

    # "pt-BR" -> ["pt-BR", "pt", <default>, "en"]
    def self.chain(locale)
      list = [locale]
      dash = locale.index("-") || locale.index("_")
      list << locale[0, dash].to_s if dash
      d = $rusp_default_locale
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
      tm = Rusp.to_time(value)
      return "" if tm.nil?
      date_only = !value.is_a?(Time) && !Rusp.digit_colon_digit?(value.to_s)
      f = format.to_s
      unless f.include?("%")
        f = lookup(loc, (date_only ? "date.formats." : "time.formats.") + f) || lookup(loc, "time.formats.default").to_s
      end
      strftime(tm, f, loc)
    end

    def self.localize(value, format: :default, locale: nil)
      l(value, format: format, locale: locale)
    end

    # strftime with the names (%B %b %A %a %p) taken from the locale. Each
    # directive (/%[-_0^#]?[a-zA-Z%]/) is found by a byte scan; text
    # between directives is copied as is.
    def self.strftime(tm, fmt, loc)
      n = fmt.bytesize
      out = String.new(capacity: n + 32)
      out.force_encoding(fmt.encoding)
      i = 0
      pos = fmt.byteindex("%", 0)
      while pos
        j = pos + 1
        c = fmt.getbyte(j).to_i
        j += 1 if c == 45 || c == 95 || c == 48 || c == 94 || c == 35 # - _ 0 ^ #
        e = fmt.getbyte(j).to_i
        if j < n && ((e >= 97 && e <= 122) || (e >= 65 && e <= 90) || e == 37)
          out << fmt.byteslice(i, pos - i).to_s
          out << I18n.directive(tm, fmt.byteslice(pos, j + 1 - pos).to_s, e, loc)
          i = j + 1
          pos = fmt.byteindex("%", i)
        else
          pos = fmt.byteindex("%", pos + 1)
        end
      end
      out << fmt.byteslice(i, n - i).to_s
      out
    end

    # One strftime directive d whose last byte is c.
    #: (Time, String, Integer, String) -> String
    def self.directive(tm, d, c, loc)
      if c == 66 then lookup(loc, "date.month_names.#{tm.month}") || tm.strftime(d)              # B
      elsif c == 98 then lookup(loc, "date.abbr_month_names.#{tm.month}") || tm.strftime(d)      # b
      elsif c == 65 then lookup(loc, "date.day_names.#{tm.wday}") || tm.strftime(d)              # A
      elsif c == 97 then lookup(loc, "date.abbr_day_names.#{tm.wday}") || tm.strftime(d)         # a
      elsif c == 112 then lookup(loc, tm.hour < 12 ? "time.am" : "time.pm") || tm.strftime(d)    # p
      else tm.strftime(d)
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
    f = Rusp.scan_datetime(v.to_s, false)
    return nil if f.nil?
    Time.utc(f[0], f[1], f[2], f[3], f[4], f[5])
  end

  #: (String, Integer, Integer) -> bool
  def self.digits?(s, at, k)
    j = 0
    while j < k
      c = s.getbyte(at + j).to_i
      return false if c < 48 || c > 57
      j += 1
    end
    true
  end

  #: (String, Integer, Integer) -> Integer
  def self.digits_at(s, at, k)
    v = 0
    j = 0
    while j < k
      v = v * 10 + s.getbyte(at + j).to_i - 48
      j += 1
    end
    v
  end

  # The leftmost date in s, as a byte scan for what
  #   /(\d{4})-(\d\d)-(\d\d)(?:[ T](\d\d):(\d\d)(?::(\d\d))?)?/  (need_seconds false)
  #   /(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)/           (need_seconds true)
  # match: [year, month, day, hour, min, sec] (0 for a part not there), or nil.
  #: (String, bool) -> Array[Integer]?
  def self.scan_datetime(s, need_seconds)
    n = s.bytesize
    p = 0
    while p + 10 <= n
      if Rusp.digits?(s, p, 4) && s.getbyte(p + 4) == 45 && Rusp.digits?(s, p + 5, 2) && s.getbyte(p + 7) == 45 &&
         Rusp.digits?(s, p + 8, 2)
        sep = s.getbyte(p + 10).to_i
        timed = p + 16 <= n && (sep == 32 || sep == 84) && Rusp.digits?(s, p + 11, 2) && s.getbyte(p + 13) == 58 &&
                Rusp.digits?(s, p + 14, 2)
        secs = timed && p + 19 <= n && s.getbyte(p + 16) == 58 && Rusp.digits?(s, p + 17, 2)
        if !need_seconds || secs
          return [Rusp.digits_at(s, p, 4), Rusp.digits_at(s, p + 5, 2), Rusp.digits_at(s, p + 8, 2),
                  timed ? Rusp.digits_at(s, p + 11, 2) : 0, timed ? Rusp.digits_at(s, p + 14, 2) : 0,
                  secs ? Rusp.digits_at(s, p + 17, 2) : 0]
        end
      end
      p += 1
    end
    nil
  end

  # Does s hold a digit, ":" and a digit in a row (/\d:\d/)?
  #: (String) -> bool
  def self.digit_colon_digit?(s)
    i = s.byteindex(":", 1)
    while i
      a = s.getbyte(i - 1).to_i
      b = s.getbyte(i + 1).to_i
      return true if a >= 48 && a <= 57 && b >= 48 && b <= 57
      i = s.byteindex(":", i + 1)
    end
    false
  end

  # Built-in English defaults; an app's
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

module Rusp
  # More locale files beyond config/locales/**/*.yml, as globs relative to
  # the app (config/initializers): `rusp build` reads the literal globs and
  # compiles the files' translations in; nothing happens at run time.
  #   Rusp.locale_files "vendor/locales/*.yml"
  def self.locale_files(*globs)
    nil
  end
end

# The top-level entry point: I18n.t, I18n.l, I18n.locale.
module I18n
  def self.t(key, **opts);          Rusp::I18n.t(key, **opts); end
  def self.translate(key, **opts);  Rusp::I18n.t(key, **opts); end
  def self.l(v, format: :default, locale: nil); Rusp::I18n.l(v, format: format, locale: locale); end
  def self.locale;                  Rusp::I18n.locale; end
  def self.locale=(l);              Rusp::I18n.locale = l; end
  def self.default_locale;          Rusp::I18n.default_locale; end
  def self.default_locale=(l);      Rusp::I18n.default_locale = l; end
  def self.available_locales;       Rusp::I18n.available_locales; end
  def self.available_locales=(l);   Rusp::I18n.available_locales = l; end
  def self.exists?(key, locale = nil); Rusp::I18n.exists?(key, locale); end
  def self.with_locale(l, &block);  Rusp::I18n.with_locale(l, &block); end
end
