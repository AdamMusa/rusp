# A rich-text body as plain text, closely enough for search: block elements end
# lines, list items get bullets, mentions read "@Name", link previews nothing.
module PlainText
  BLOCKS = %w[p div h1 h2 h3 h4 h5 h6 blockquote pre ul ol li figure table tr]

  def self.from_html(html)
    return "" if html.nil? || html.empty?
    out = +""
    skip = 0
    HtmlScan.each(html) do |text, tag|
      if tag.nil?
        out << HtmlScan.decode(text.to_s) if skip == 0
        next
      end
      name = tag.name
      if name == "action-text-attachment"
        if tag.closing
          skip -= 1 if skip > 0
        else
          if tag["content-type"].to_s == "application/vnd.campfire.mention"
            u = RichTextRenderer.mentioned_user(tag)
            out << "@" + u.name.to_s unless u.nil?
          end
          skip += 1 unless tag.self_closing
        end
        next
      end
      next if skip > 0
      if name == "br"
        out << "\n"
      elsif BLOCKS.include?(name) && tag.closing
        out << "\n"
      end
    end
    out.strip
  end
end
