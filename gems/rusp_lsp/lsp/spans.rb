# Code spans: the Ruby of a file, line by line, with where each piece
# starts, so a check reads Ruby the same way in a .rb file and in the
# <% %> tags of a template, and reports the template's own line and column.
module RuspLsp
  class Span
    attr_accessor :code #: String
    attr_accessor :blank #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :output #: bool

    #: (String, Integer, Integer, bool) -> void
    def initialize(code, line, col, output)
      @code = code
      @blank = Text.blank_strings(code)
      @line = line
      @col = col
      @output = output
    end
  end

  module Spans
    # A Ruby file: one span per line of code (comments, heredoc bodies out).
    #: (Array[String]) -> Array[Span]
    def self.ruby(lines)
      out = [Span.new("", 0, 0, false)]
      out.pop
      Text.code_lines(lines).each_with_index do |c, i|
        out << Span.new(c, i, 0, false) unless c.strip.empty?
      end
      out
    end

    # A template: the code of each <% %> / <%= %> tag (not <%# %>), one span
    # per line of the tag.
    #: (Array[String]) -> Array[Span]
    def self.erb(lines)
      out = [Span.new("", 0, 0, false)]
      out.pop
      text = lines.join("\n")
      pos = 0
      line = 0
      col = 0
      n = text.length
      while pos < n
        open_at = text.index("<%", pos)
        break if open_at.nil?
        # advance line/col to open_at
        seg = text[pos, open_at - pos].to_s
        nl = seg.count("\n")
        if nl > 0
          line += nl
          col = seg.length - seg.rindex("\n").to_i - 1
        else
          col += seg.length
        end
        close_at = text.index("%>", open_at + 2)
        close_at = n if close_at.nil?
        tag = text[open_at + 2, close_at - open_at - 2].to_s
        start = 2
        output = false
        if tag.start_with?("%")
          # <%% is a literal <%
        elsif tag.start_with?("#")
          # comment
        else
          if tag.start_with?("==")
            start += 2
            output = true
          elsif tag.start_with?("=")
            start += 1
            output = true
          elsif tag.start_with?("-")
            start += 1
          end
          code = tag[start - 2, tag.length - (start - 2)].to_s
          code = code[0, code.length - 1].to_s if code.end_with?("-")
          # split the tag's code into lines
          l = line
          c = col + start
          code.split("\n", -1).each_with_index do |piece, k|
            if k > 0
              l += 1
              c = 0
            end
            p = Text.strip_comment(piece)
            out << Span.new(p, l, c, output) unless p.strip.empty?
          end
        end
        whole = text[open_at, close_at + 2 - open_at].to_s
        nl2 = whole.count("\n")
        if nl2 > 0
          line += nl2
          col = whole.length - whole.rindex("\n").to_i - 1
        else
          col += whole.length
        end
        pos = close_at + 2
      end
      out
    end
  end
end
