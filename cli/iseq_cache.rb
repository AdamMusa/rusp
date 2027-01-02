# The rusp command's own Ruby, compiled once: Ruby asks
# RubyVM::InstructionSequence.load_iseq for each file it loads, and for
# Rusp's files (cli/, lib/) this answers with the instructions compiled on
# an earlier run, kept in <cache>/iseq/ beside the file's path, size and
# time and the Ruby version. 26,000 lines are read back in about a third
# of the time compiling them takes (about 60 ms less before every
# command). A file that changed, another Ruby or anything unexpected:
# compiled as usual (and kept for the next run when the cache folder is
# writable). RUSP_ISEQ_CACHE=0 turns it off.
#
#   RuspIseqCache.install(rusp_home, cache_dir)   # before the CLI loads
module RuspIseqCache
  @root = ""
  @dir = ""

  def self.install(root, cache)
    return unless defined?(RubyVM::InstructionSequence) && RubyVM::InstructionSequence.respond_to?(:load_from_binary)
    return if root.to_s.empty? || cache.to_s.empty? || ENV["RUSP_ISEQ_CACHE"].to_s == "0"
    @root = File.expand_path(root) + "/"
    @dir = File.join(cache, "iseq")
    class << RubyVM::InstructionSequence
      def load_iseq(path)
        RuspIseqCache.fetch(path)
      end
    end
  end

  # The compiled file, or nil (Ruby then compiles it itself).
  def self.fetch(path)
    return nil unless path.start_with?(@root) && path.end_with?(".rb")
    st = File.stat(path)
    head = "#{path} #{st.size} #{st.mtime.to_f} #{RUBY_VERSION} #{RUBY_PLATFORM}\n" # (the path too: the instructions name their file)
    kept = File.join(@dir, path.delete_prefix(@root).tr("/", "%") + ".iseq")
    if File.exist?(kept)
      data = File.binread(kept)
      if data.start_with?(head)
        begin
          return RubyVM::InstructionSequence.load_from_binary(data.byteslice(head.bytesize, data.bytesize - head.bytesize))
        rescue StandardError
          nil # (unreadable: compiled again below)
        end
      end
    end
    iseq = RubyVM::InstructionSequence.compile_file(path)
    begin
      Dir.mkdir(File.dirname(@dir), 0o700) unless Dir.exist?(File.dirname(@dir))
      Dir.mkdir(@dir, 0o700) unless Dir.exist?(@dir)
      tmp = "#{kept}.#{Process.pid}"
      File.binwrite(tmp, head + iseq.to_binary)
      File.rename(tmp, kept)
    rescue StandardError
      nil # (a read-only cache: compiled each time)
    end
    iseq
  rescue SyntaxError, StandardError
    nil # (Ruby compiles it and reports what is wrong)
  end
end
