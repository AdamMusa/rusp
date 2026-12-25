# Times as the original app stores them in SQLite ("2026-03-02 15:40:00.123456", UTC)
# and as Campfire's views print them, without parsing through Time.
module Clock
  # "YYYY-MM-DD HH:MM:SS.ffffff", now.
  def self.now_db
    t = Time.now
    Clock.db(t.to_i) + "." + format("%06d", t.usec)
  end

  # "YYYY-MM-DD HH:MM:SS" of a Unix time.
  def self.db(epoch)
    Time.at(epoch).utc.strftime("%Y-%m-%d %H:%M:%S")
  end

  # Days since 1970-01-01 of a civil date (H. Hinnant's days_from_civil).
  def self.days(y, m, d)
    y -= 1 if m <= 2
    era = (y >= 0 ? y : y - 399) / 400
    yoe = y - era * 400
    mp = (m + 9) % 12
    doy = (153 * mp + 2) / 5 + d - 1
    doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    era * 146_097 + doe - 719_468
  end

  def self.num(s, from, len)
    v = 0
    i = from
    stop = from + len
    while i < stop
      c = s.getbyte(i).to_i
      v = v * 10 + (c - 48) if c >= 48 && c <= 57
      i += 1
    end
    v
  end

  # Unix seconds of a stored time.
  def self.epoch(s)
    return 0 if s.bytesize < 19
    Clock.days(Clock.num(s, 0, 4), Clock.num(s, 5, 2), Clock.num(s, 8, 2)) * 86_400 +
      Clock.num(s, 11, 2) * 3600 + Clock.num(s, 14, 2) * 60 + Clock.num(s, 17, 2)
  end

  # Milliseconds (to_fs(:epoch) in Campfire's views).
  def self.epoch_ms(s)
    ms = 0
    if s.bytesize > 20 && s.getbyte(19) == 46
      ms = Clock.num((s + "000")[20, 3].to_s, 0, 3)
    end
    Clock.epoch(s) * 1000 + ms
  end

  # iso8601: "2026-02-28T10:20:00Z"
  def self.iso8601(s)
    return "" if s.bytesize < 19
    s[0, 10].to_s + "T" + s[11, 8].to_s + "Z"
  end

  # to_fs(:number): "20260102160000"
  def self.number(s)
    return "" if s.bytesize < 19
    s[0, 4].to_s + s[5, 2].to_s + s[8, 2].to_s + s[11, 2].to_s + s[14, 2].to_s + s[17, 2].to_s
  end
end
