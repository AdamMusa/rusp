# The docs as a reference that keeps up with the code, checked on the
# source (no build needed):
#
# - every RUSP_* variable that lib/ or cli/ names is mentioned in docs/
#   (docs/settings.md lists them all);
# - every relative link in docs/*.md and README.md names a file that exists,
#   and its #fragment a heading of that file (GitHub's heading ids).
#
#   ruby test/docs_feature_test.rb
require "minitest/autorun"

ROOT = File.expand_path("..", __dir__)

module Docs
  def self.files
    Dir.glob(File.join(ROOT, "docs/*.md")).sort + [File.join(ROOT, "README.md")]
  end

  # The source files of lib/ (without the integrations' own test suites) and cli/.
  def self.sources
    listed = IO.popen(["git", "-C", ROOT, "ls-files", "lib", "cli"], err: File::NULL, &:read).to_s.split("\n")
    listed = Dir.glob("{lib,cli}/**/*.rb", base: ROOT) if listed.empty?
    listed.select { |f| f.end_with?(".rb") && !f.include?("/test/") }.map { |f| File.join(ROOT, f) }
  end

  # GitHub's id for a heading: lower case, letters, digits, "-" and "_"
  # kept, spaces made "-", other punctuation dropped (as Rusp::Markdown).
  def self.slug(text)
    plain = text.gsub(/`([^`]*)`/, '\1').gsub(/\[([^\]]*)\]\([^)]*\)/, '\1').gsub(/[*_]{1,3}([^*_]+)[*_]{1,3}/, '\1')
    plain.downcase.each_char.map do |ch|
      if ch.match?(/[a-z0-9_-]/) then ch
      elsif ch == " " then "-"
      elsif ch.ord >= 0x80 && !(0x2000..0x206F).cover?(ch.ord) && !(0x2190..0x21FF).cover?(ch.ord) && ch.ord != 0x2212 then ch
      else ""
      end
    end.join
  end

  def self.anchors(path)
    @anchors ||= {}
    @anchors[path] ||= begin
      seen = Hash.new(0)
      fence = false
      File.read(path, encoding: "UTF-8").each_line.filter_map do |line|
        fence = !fence if line.lstrip.start_with?("```")
        next if fence || line.lstrip.start_with?("```")
        m = line.match(/\A(\#{1,6}) (.+?)\s*#*\s*\z/)
        next unless m
        base = slug(m[2])
        n = seen[base]
        seen[base] += 1
        n.zero? ? base : "#{base}-#{n}"
      end
    end
  end
end

class DocsTest < Minitest::Test
  def test_every_rusp_variable_is_documented
    names = Docs.sources.flat_map { |f| File.read(f, encoding: "UTF-8").scan(/"(RUSP_[A-Z0-9_]+)"/).flatten }.uniq.sort
    assert_operator names.size, :>, 50
    docs = Docs.files.map { |f| File.read(f, encoding: "UTF-8") }.join("\n")
    missing = names.reject { |n| docs.match?(/\b#{n}\b/) }
    assert_empty missing, "RUSP_* variables read in lib/ or cli/ that no page of docs/ mentions (add them to docs/settings.md)"
  end

  def test_relative_links_resolve
    broken = []
    Docs.files.each do |file|
      fence = false
      File.read(file, encoding: "UTF-8").each_line.with_index(1) do |line, n|
        fence = !fence if line.lstrip.start_with?("```")
        next if fence
        line.scan(/\]\(([^)\s]+)\)/).flatten.each do |target|
          next if target.match?(%r{\A[a-z][a-z0-9+.-]*:}i) # http:, https:, mailto:
          path, frag = target.split("#", 2)
          dest = path.empty? ? file : File.expand_path(path, File.dirname(file))
          rel = "#{file.delete_prefix(ROOT + "/")}:#{n}: #{target}"
          if !File.exist?(dest)
            broken << "#{rel} (no such file)"
          elsif frag && dest.end_with?(".md") && !Docs.anchors(dest).include?(frag)
            broken << "#{rel} (no such heading)"
          end
        end
      end
    end
    assert_empty broken, "links in docs/ and README.md that lead nowhere"
  end
end
