# Rusp::LiveBlocks -- the diff of a live view whose HTML is built as one
# String (the built-in tools: Rusp::ToolLive, the dashboard's
# Rusp::DashboardLive). The HTML is cut into blocks after closing tags of
# block elements (a table row, a list item, a div...), and each block is an
# item of one loop: an update sends the blocks whose text changed, the
# ones that moved one place up or down as moves, and the new count -- a
# changed table cell costs its row, not the page.
module Rusp
  module LiveBlocks
    # The closing tags a block ends after.
    ENDS = %w[tr li div p h1 h2 h3 table thead tbody nav form header section dl pre ul ol aside main details]

    # The root (statics 1: one slot) holding the loop (statics 1 per item).
    #: (Rusp::LiveWriter, String) -> void
    def self.write(w, html)
      o = w.buf
      w.open_root(1, 1)
      w.open_comp(0, 1, 1)
      n = html.bytesize
      from = 0
      while from < n
        stop = LiveBlocks.block_end(html, from)
        w.item_begin
        s = o.bytesize
        o << html.byteslice(from, stop - from).to_s
        w.slot(0, s)
        w.item_end
        from = stop
      end
      w.close_comp
      w.close_root
      nil
    end

    # Where the block starting at `from` ends: after the next closing tag
    # of ENDS (or at the end).
    #: (String, Integer) -> Integer
    def self.block_end(html, from)
      n = html.bytesize
      i = from
      while i < n
        j = html.byteindex("</", i)
        return n if j.nil?
        k = j + 2
        while k < n
          b = html.getbyte(k).to_i
          break unless (b >= 97 && b <= 122) || (b >= 49 && b <= 54)
          k += 1
        end
        return k + 1 if k < n && html.getbyte(k) == 62 && ENDS.include?(html.byteslice(j + 2, k - j - 2).to_s)
        i = j + 2
      end
      n
    end
  end
end
