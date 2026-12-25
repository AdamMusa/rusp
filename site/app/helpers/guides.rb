# Rusp's repository, and its README.md and docs/*.md (embedded by
# config/app.rb): the sections and code blocks the pages show.
module Guides
  REPO = "https://github.com/AdamMusa/rusp"
  SOURCE_BASE = REPO + "/blob/master/"

  #: (String) -> String
  def self.source(file)
    Rusp.embedded_file("docs/" + file).to_s
  end

  # The level of a Markdown heading line (outside code), else 0.
  #: (String) -> Integer
  def self.heading_level(line)
    k = 0
    k += 1 while k < line.length && line[k] == "#"
    return 0 if k == 0 || k > 6
    k == line.length || line[k] == " " ? k : 0
  end

  # The section of a document under the heading with this text: its lines
  # up to the next heading of the same or a higher level, with heading
  # levels moved so that it starts at level 2.
  #: (String, String) -> String
  def self.section(src, heading)
    out = +""
    level = 0
    shift = 0
    fence = false
    src.split("\n").each do |line|
      fence = !fence if line.lstrip.start_with?("```") || line.lstrip.start_with?("~~~")
      hl = fence || line.lstrip.start_with?("```") ? 0 : heading_level(line)
      if level == 0
        if hl > 0 && line[hl, line.length - hl].to_s.strip == heading
          level = hl
          shift = 2 - hl
          out << ("#" * 2) << line[hl, line.length - hl].to_s << "\n"
        end
        next
      end
      break if hl > 0 && hl <= level
      if hl > 0
        out << ("#" * (hl + shift)) << line[hl, line.length - hl].to_s << "\n"
      else
        out << line << "\n"
      end
    end
    out
  end

  # The code of each fenced block in a section of a file.
  #: (String, String) -> Array[String]
  def self.code_blocks(file, heading)
    out = [""]
    out.pop
    cur = +""
    inside = false
    section(source(file), heading).split("\n").each do |line|
      if line.lstrip.start_with?("```")
        out << cur if inside
        cur = +""
        inside = !inside
      elsif inside
        cur << line << "\n"
      end
    end
    out
  end
end
