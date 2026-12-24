# A small HTML scanner for message bodies: yields text runs and tags, with
# each tag's name and attributes. Enough for the bodies Lexxy and Trix write.
class HtmlTag
  attr_reader :name, :closing, :self_closing, :raw
  attr_accessor :attrs

  def initialize(name, closing, self_closing, raw, attrs)
    @name = name
    @closing = closing
    @self_closing = self_closing
    @raw = raw
    @attrs = attrs
  end

  def [](key)
    @attrs.each { |a| return a[1] if a[0] == key }
    nil
  end
end

module HtmlScan
  TAG = /\A<(\/?)([a-zA-Z][a-zA-Z0-9-]*)((?:\s+[^\s"'>\/=]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>/
  ATTR = /([^\s"'>\/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/

  # Calls the block with (text, nil) for text and (nil, tag) for tags.
  def self.each(html)
    i = 0
    n = html.length
    while i < n
      lt = html.index("<", i)
      if lt.nil?
        yield html[i, n - i].to_s, nil
        break
      end
      yield html[i, lt - i].to_s, nil if lt > i
      rest = html[lt, n - lt].to_s
      if rest.start_with?("<!--")
        e = html.index("-->", lt + 4)
        i = e.nil? ? n : e + 3
        next
      end
      m = rest.match(TAG)
      if m.nil?
        yield "<", nil
        i = lt + 1
        next
      end
      attrs = []
      m[3].to_s.scan(ATTR).each do |a|
        attrs << [a[0].to_s.downcase, HtmlScan.decode((a[1] || a[2] || a[3] || "").to_s)]
      end
      yield nil, HtmlTag.new(m[2].to_s.downcase, !m[1].to_s.empty?, !m[4].to_s.empty?, m[0].to_s, attrs)
      i = lt + m[0].to_s.length
    end
  end

  def self.decode(s)
    return s unless s.include?("&")
    s.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", "\"").gsub("&#39;", "'").gsub("&nbsp;", " ").gsub("&amp;", "&")
  end
end
