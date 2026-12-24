class Ban < ApplicationRecord
  belongs_to :user

  def self.banned?(ip_address)
    exists?(ip_address: ip_address.to_s)
  end

  # Loopback, private and link-local addresses are never banned.
  def self.public_ip?(ip)
    s = ip.to_s
    return false if s.empty?
    return false if s.start_with?("127.") || s.start_with?("10.") || s.start_with?("192.168.") || s.start_with?("169.254.")
    return false if s == "::1" || s.start_with?("fe80:") || s.start_with?("fc") || s.start_with?("fd")
    if s.start_with?("172.")
      second = s.split(".")[1].to_i
      return false if second >= 16 && second <= 31
    end
    true
  end
end
