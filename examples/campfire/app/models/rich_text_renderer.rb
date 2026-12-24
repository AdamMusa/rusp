# How a message's rich text reaches the page (MessagesHelper#message_presentation):
# Action Text attachments become their partials (a mention's avatar and name,
# a link preview's card), every tag and attribute outside the safe lists is
# dropped (ContentFilters::SanitizeTags, SanitizeAttributes), bare URLs in text
# become links (auto_link, target _blank), all inside Action Text's
# <div class="lexxy-content">.
module RichTextRenderer
  MENTION = "application/vnd.campfire.mention"
  OPENGRAPH = "application/vnd.actiontext.opengraph-embed"

  TAGS = %w[a abbr acronym address b big blockquote br cite code dd del dfn div dl dt em h1 h2 h3 h4 h5 h6 hr i ins kbd li ol
            p pre samp small span strong sub sup time tt ul var s u mark table thead tbody tfoot tr th td figure figcaption]
  ATTRIBUTES = %w[href src width height alt cite datetime title class name xml:lang abbr data-language target]
  VOID = %w[br hr img]

  # The user an attachment names: a signed GlobalID, or (users only, as
  # lib/rails_ext/action_text_attachables.rb allows) one whose signature no
  # longer verifies.
  def self.mentioned_user(tag)
    sgid = tag["sgid"].to_s
    return nil if sgid.empty?
    ref = Facet::RailsCompat.locate_sgid(sgid, "attachable")
    ref = RichTextRenderer.unverified_user(sgid) if ref.nil?
    return nil if ref.nil? || ref[0].to_s != "User"
    User.find_by(id: ref[1].to_i)
  end

  def self.unverified_user(sgid)
    dash = sgid.index("--")
    payload = dash ? sgid[0, dash].to_s : sgid
    raw = Facet::RailsCompat.decode(payload)
    return nil if raw.nil?
    text = raw.force_encoding(Encoding::BINARY)
    m = text.match(/gid:\/\/[a-z_-]+\/User\/(\d+)/)
    if m.nil?
      inner = text.match(/"message":"([^"]+)"/)
      return nil if inner.nil?
      d = Facet::RailsCompat.decode(inner[1].to_s)
      return nil if d.nil?
      m = d.force_encoding(Encoding::BINARY).match(/gid:\/\/[a-z_-]+\/User\/(\d+)/)
      return nil if m.nil?
    end
    ["User", m[1].to_i]
  end

  def self.mentioned_user_ids(html)
    ids = []
    return ids unless html.include?(MENTION)
    HtmlScan.each(html) do |_text, tag|
      next if tag.nil? || tag.closing || tag.name != "action-text-attachment"
      next unless tag["content-type"].to_s == MENTION
      u = RichTextRenderer.mentioned_user(tag)
      ids << u.id.to_i unless u.nil? || ids.include?(u.id.to_i)
    end
    ids
  end

  def self.render(html)
    out = +"<div class=\"lexxy-content\">\n  "
    out << RichTextRenderer.body(html)
    out << "\n</div>\n"
    out
  end

  def self.body(html)
    out = +""
    skip = 0
    in_link = 0
    HtmlScan.each(html) do |text, tag|
      if tag.nil?
        next if skip > 0
        t = text.to_s
        if in_link > 0
          out << RichTextRenderer.escape_text(t)
        else
          out << RichTextRenderer.auto_link(t)
        end
        next
      end
      name = tag.name
      if name == "action-text-attachment"
        if tag.closing
          skip -= 1 if skip > 0
        else
          out << RichTextRenderer.attachment(tag) if skip == 0
          skip += 1 unless tag.self_closing
        end
        next
      end
      next if skip > 0
      if name == "script" || name == "style"
        skip += 1 unless tag.closing || tag.self_closing
        next
      end
      next unless TAGS.include?(name)
      if tag.closing
        in_link -= 1 if name == "a" && in_link > 0
        out << "</" << name << ">"
        next
      end
      in_link += 1 if name == "a" && !tag.self_closing
      out << "<" << name
      tag.attrs.each do |a|
        an = a[0].to_s
        next unless ATTRIBUTES.include?(an)
        v = a[1].to_s
        next if (an == "href" || an == "src" || an == "cite") && !RichTextRenderer.safe_url?(v)
        out << " " << an << "=\"" << Facet.escape_html(v) << "\""
      end
      out << ">"
    end
    out
  end

  def self.safe_url?(v)
    s = v.strip.downcase
    return true unless s.include?(":")
    s.start_with?("http:") || s.start_with?("https:") || s.start_with?("mailto:") || s.start_with?("tel:") || s.start_with?("/") || s.start_with?("#")
  end

  def self.escape_text(t)
    Facet.escape_html(HtmlScan.decode(t))
  end

  URL = /https?:\/\/[^\s<>"']+[^\s<>"'.,;:!?)\]]/

  # Rails' auto_link on a text run: http(s) URLs become links (target _blank).
  def self.auto_link(t)
    s = HtmlScan.decode(t)
    return Facet.escape_html(s) unless s.include?("http")
    out = +""
    rest = s
    while (m = rest.match(URL))
      pre = m.pre_match.to_s
      url = m[0].to_s
      out << Facet.escape_html(pre)
      e = Facet.escape_html(url)
      out << "<a target=\"_blank\" href=\"" << e << "\">" << e << "</a>"
      rest = m.post_match.to_s
    end
    out << Facet.escape_html(rest)
    out
  end

  def self.attachment(tag)
    ct = tag["content-type"].to_s
    if ct == MENTION
      u = RichTextRenderer.mentioned_user(tag)
      return "" if u.nil?
      return "<span class=\"mention\"><a title=\"" + Facet.escape_html(u.title) + "\" class=\"btn avatar\" href=\"/users/" + u.id.to_s +
             "\"><img src=\"" + Facet.escape_html(u.avatar_path) + "\" width=\"48\" height=\"48\"></a> " + Facet.escape_html(u.name.to_s) + "</span>"
    end
    return RichTextRenderer.opengraph(tag) if ct == OPENGRAPH
    ""
  end

  # A link preview: Trix kept its details as attributes, Lexxy inside `content`.
  def self.opengraph(tag)
    href = ""
    url = ""
    title = ""
    desc = ""
    if !tag["filename"].to_s.empty?
      href = tag["href"].to_s
      url = tag["url"].to_s
      title = tag["filename"].to_s
      desc = tag["caption"].to_s
    else
      c = tag["content"].to_s
      tm = c.match(/og-embed__title">\s*<a href="([^"]*)"[^>]*>([^<]*)</)
      if tm
        href = HtmlScan.decode(tm[1].to_s)
        title = HtmlScan.decode(tm[2].to_s)
      end
      dm = c.match(/og-embed__description">([^<]*)</)
      desc = HtmlScan.decode(dm[1].to_s) if dm
      im = c.match(/og-embed__image">\s*<img src="([^"]*)"/)
      url = HtmlScan.decode(im[1].to_s) if im
    end
    return "" if title.empty?
    href = "" unless RichTextRenderer.web_url?(href)
    url = "" unless RichTextRenderer.web_url?(url)
    twitter = url.start_with?("https://pbs.twimg.com/profile_images")
    out = +"\n    <div class=\"og-embed gap " + (twitter ? "og-embed--twitter-avatar" : "") + "\">\n      <div class=\"og-embed__content\">\n        <div class=\"og-embed__title\">\n          "
    t = Facet.escape_html(RichTextRenderer.truncate(title, 280))
    out << (href.empty? ? t : "<a href=\"" + Facet.escape_html(href) + "\">" + t + "</a>")
    out << "\n        </div>\n        <div class=\"og-embed__description\">" << Facet.escape_html(RichTextRenderer.truncate(desc, 560)) << "</div>\n      </div>"
    unless url.empty?
      out << "\n        <div class=\"og-embed__image\">\n          <img src=\"" << Facet.escape_html(url) << "\" class=\"image center\" alt=\"\">\n        </div>"
    end
    out << "\n    </div>\n  "
    out
  end

  def self.web_url?(v)
    return false unless v.start_with?("http://") || v.start_with?("https://")
    host = v.split("/")[2].to_s.downcase
    !host.empty? && !host.include?("%") && host.include?(".") && host.split(".").last.to_s.match?(/[a-z]/)
  end

  def self.truncate(s, n)
    s.length > n ? s[0, n - 1].to_s + "…" : s
  end
end
