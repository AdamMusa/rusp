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

  $campfire_vapid = nil
  $campfire_vapid_read = false

  # config/initializers/vapid.rb: the keys from VAPID_PUBLIC_KEY and
  # VAPID_PRIVATE_KEY, and the contact WebPush::Notification sends.
  #: () -> Facet::WebPush::Vapid?
  def self.vapid
    return $campfire_vapid if $campfire_vapid_read
    $campfire_vapid_read = true
    pub = ENV["VAPID_PUBLIC_KEY"].to_s
    priv = ENV["VAPID_PRIVATE_KEY"].to_s
    unless pub.empty? || priv.empty?
      begin
        $campfire_vapid = Facet::WebPush::Vapid.new(subject: "mailto:support@37signals.com", public_key: pub, private_key: priv)
      rescue ArgumentError => e
        Facet.log("VAPID keys unusable, Web Push is off: #{e.message}")
      end
    end
    $campfire_vapid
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
