module Campfire
  def self.app_version
    v = ENV["APP_VERSION"].to_s
    v.empty? ? "dev" : v
  end

  def self.git_revision
    v = ENV["GIT_REVISION"].to_s
    v.empty? ? "dev" : v
  end

  def self.vapid_public_key
    ENV["VAPID_PUBLIC_KEY"].to_s
  end
end

module Campfire
  # ERB::Util.url_encode
  def self.url_encode(s)
    out = +""
    s.each_byte do |b|
      if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 46 || b == 95 || b == 126
        out << b.chr
      else
        out << "%" << format("%02X", b)
      end
    end
    out
  end
end
