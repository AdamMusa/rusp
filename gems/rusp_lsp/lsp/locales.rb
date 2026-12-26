# config/locales/*.yml read for their keys and lines (not their values):
# "posts.index.title" for en: posts: index: title:, the locale left out as
# t("posts.index.title") leaves it out.
module RuspLsp
  module Locales
    # Adds file's keys to keys (key -> "file:line"); rel names the file.
    #: (String, String, Hash[String, String]) -> void
    def self.read(text, rel, keys)
      stack_ind = [0]
      stack_ind.pop
      stack_key = Text.strs
      block = -1
      Text.lines(text).each_with_index do |raw, ln|
        next if raw.strip.empty? || raw.strip.start_with?("#")
        ind = Text.indent(raw)
        if block >= 0
          next if ind > block
          block = -1
        end
        s = raw.strip
        next if s.start_with?("-") || s.start_with?("---")
        m = s.match(/\A(?:"([^"]+)"|'([^']+)'|([^:#\s][^:#]*?))\s*:(?:\s+(.*))?\z/)
        next if m.nil?
        key = m[1] ? m[1].to_s : (m[2] ? m[2].to_s : m[3].to_s)
        value = m[4].to_s.strip
        while !stack_ind.empty? && stack_ind.last >= ind
          stack_ind.pop
          stack_key.pop
        end
        stack_ind << ind
        stack_key << key
        block = ind if value.start_with?("|") || value.start_with?(">")
        next if stack_key.length < 2
        full = stack_key[1, stack_key.length - 1].to_a.join(".")
        keys[full] = rel + ":" + ln.to_s unless keys.key?(full)
      end
    end
  end
end
