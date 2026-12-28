# multipart/form-data (RFC 7578): HTML forms with file inputs.
#
#   <%= form_with model: @user, multipart: true do |f| %>
#     <%= f.file_field :avatar %>
#
#   def update
#     file = params.require(:user).file(:avatar)   # a Rusp::UploadedFile, or nil
#     file.original_filename; file.content_type; file.size; file.read; file.path
#   end
#
# The body is parsed only when a handler reads params (or the request's
# multipart) and the Content-Type says multipart/form-data. Text fields
# join params like form fields (`post[title]`); files are kept apart, as
# Rusp::UploadedFile. A file larger than RUSP_UPLOAD_MEMORY_BYTES (default
# 1 MiB) is written to a temp file while parsing and not kept in memory;
# temp files are deleted when the response has been built.
#
# Limits: the whole body is bounded by RUSP_MAX_BODY_BYTES (413), the
# number of parts by RUSP_MAX_MULTIPART_PARTS (default 128, 413), and a
# missing or malformed boundary or a truncated body is a 400.
require_relative "../crypto/secure_random"

module Rusp
  # rusp build folds multipart bodies away (-D RUSP_UPLOADS=false) for an
  # app with no template and no upload in its code: a multipart body is then
  # a 400, like a malformed one.
  RUSP_UPLOADS = true unless defined?(RUSP_UPLOADS)

  class UploadedFile
    attr_reader :field_name #: String
    attr_reader :original_filename #: String
    attr_reader :content_type #: String
    attr_reader :size #: Integer
    # @rbs @data: String?
    # @rbs @path: String?

    #: (String, String, String, String?, String?, Integer) -> void
    def initialize(field_name, filename, content_type, data, path, size)
      @field_name = field_name
      @original_filename = filename
      @content_type = content_type
      @data = data
      @path = path
      @size = size
    end

    # An upload built from bytes in hand (tests, seeds, other sources).
    #: (String, ?filename: String, ?content_type: String) -> Rusp::UploadedFile
    def self.from_bytes(data, filename: "file", content_type: "")
      ct = content_type.empty? ? Rusp.mime_type(filename) : content_type
      UploadedFile.new("", UploadedFile.sanitize_filename(filename), ct, data.b, nil, data.bytesize)
    end

    def filename
      @original_filename
    end

    # The file's bytes (binary).
    #: () -> String
    def read
      d = @data
      return d if d
      File.binread(@path.to_s).b
    end

    def rewind
      self
    end

    # A path on disk holding the bytes (a small upload is written out on
    # first use), for handing to other programs or copying.
    #: () -> String
    def path
      pa = @path
      return pa if pa
      pa = UploadedFile.temp_path
      File.binwrite(pa, @data.to_s)
      @path = pa
      pa
    end

    def to_path
      path
    end

    def tempfile
      path
    end

    def in_memory?
      !@data.nil?
    end

    # Removes the temp file, if there is one.
    #: () -> void
    def unlink
      pa = @path
      return if pa.nil?
      File.delete(pa) if File.exist?(pa)
      @path = nil
      nil
    end

    def inspect
      "#<Rusp::UploadedFile #{@original_filename} (#{@content_type}, #{@size} bytes)>"
    end

    #: () -> String
    def self.temp_path
      dir = ENV["TMPDIR"].to_s
      dir = "/tmp" if dir.empty?
      dir = dir.delete_suffix("/")
      "#{dir}/rusp-upload-#{SecureRandom.hex(12)}"
    end

    # The last path component, without control characters (browsers may
    # send a full Windows path; a name must never climb directories).
    #: (String) -> String
    def self.sanitize_filename(name)
      n = name.to_s
      slash = n.rindex("/")
      n = n[(slash + 1)..].to_s if slash
      bs = n.rindex("\\")
      n = n[(bs + 1)..].to_s if bs
      n = n.gsub(/[\x00-\x1f\x7f]/, "")
      n = "file" if n.empty? || n == "." || n == ".."
      n
    end
  end

  # A parsed multipart/form-data body.
  class Multipart
    attr_reader :fields #: Hash[String, String]
    attr_reader :files

    #: () -> void
    def initialize
      @fields = Params.table
      f = [UploadedFile.new("", "", "", nil, nil, 0)]
      f.pop
      @files = f
    end

    #: () -> void
    def cleanup
      @files.each(&:unlink)
    end

    #: () -> Integer
    def self.memory_limit
      v = ENV["RUSP_UPLOAD_MEMORY_BYTES"]
      v.nil? || v.empty? ? 1024 * 1024 : v.to_i
    end

    #: () -> Integer
    def self.max_parts
      v = ENV["RUSP_MAX_MULTIPART_PARTS"]
      v.nil? || v.empty? ? 128 : v.to_i
    end

    # RFC 2046 5.1.1: 1-70 characters from a restricted set, not ending in
    # a space.
    #: (String?) -> bool
    def self.valid_boundary?(b)
      return false if b.nil? || b.empty? || b.bytesize > 70 || b.end_with?(" ")
      b.match?(/\A[0-9A-Za-z'()+_,\-.\/:=? ]+\z/)
    end

    #: (String, String?) -> Rusp::Multipart
    def self.parse(body, boundary)
      raise BadRequest, "malformed multipart boundary" unless Multipart.valid_boundary?(boundary)
      m = Multipart.new
      begin
        Multipart.parse_into(m, body, boundary.to_s)
      rescue => e
        # A malformed tail after large parts: their temp files would have
        # been left behind (the request never got its Multipart to clean).
        m.cleanup
        raise e
      end
      m
    end

    #: (Rusp::Multipart, String, String) -> void
    def self.parse_into(m, body, boundary)
      data = body.b
      len = data.bytesize
      delim = ("--" + boundary.to_s).b
      sep = ("\r\n--" + boundary.to_s).b
      # The first delimiter: at the very start, or after a preamble.
      pos = 0
      if data.byteslice(0, delim.bytesize) == delim
        pos = delim.bytesize
      else
        i = data.index(sep)
        raise BadRequest, "malformed multipart body (no boundary)" if i.nil?
        pos = i + sep.bytesize
      end
      mem = Multipart.memory_limit
      maxp = Multipart.max_parts
      nparts = 0
      while true
        # After a delimiter: "--" closes the body, else (transport padding)
        # CRLF and a part follows.
        raise BadRequest, "malformed multipart body (truncated)" if pos + 2 > len
        break if data.getbyte(pos) == 45 && data.getbyte(pos + 1) == 45
        pos += 1 while pos < len && (data.getbyte(pos) == 32 || data.getbyte(pos) == 9)
        unless data.getbyte(pos) == 13 && data.getbyte(pos + 1) == 10
          raise BadRequest, "malformed multipart body (bad delimiter)"
        end
        pos += 2
        nparts += 1
        raise PayloadTooLarge, "too many multipart parts (limit #{maxp})" if nparts > maxp
        if data.getbyte(pos) == 13 && data.getbyte(pos + 1) == 10
          he = pos - 2 # a part with no headers starts straight with CRLF
        else
          he = data.index("\r\n\r\n".b, pos)
          raise BadRequest, "malformed multipart body (part headers)" if he.nil?
        end
        raise BadRequest, "multipart part headers too large" if he - pos > 16 * 1024
        head = he > pos ? data.byteslice(pos, he - pos).to_s.force_encoding(Encoding::UTF_8) : ""
        raise BadRequest, "invalid UTF-8 in multipart part headers" unless head.valid_encoding?
        bstart = he + 4
        bend = data.index(sep, bstart)
        raise BadRequest, "malformed multipart body (truncated)" if bend.nil?
        Multipart.add_part(m, head, data, bstart, bend - bstart, mem)
        pos = bend + sep.bytesize
      end
      nil
    end

    #: (Rusp::Multipart, String, String, Integer, Integer, Integer) -> void
    def self.add_part(m, head, data, off, n, mem)
      name = nil
      filename = nil
      ctype = ""
      head.split("\r\n").each do |line|
        c = line.index(":")
        next if c.nil?
        hname = line[0, c].to_s.strip.downcase
        value = line[(c + 1)..].to_s.strip
        if hname == "content-disposition"
          params = Multipart.disposition_params(value)
          name = params["name"]
          filename = params["filename*"] || params["filename"]
        elsif hname == "content-type"
          # The client's claim is kept only if it is a plain media type:
          # it is served back as Content-Type (attachments), so CR/LF
          # or other bytes in it would inject response headers.
          ctype = Multipart.media_type?(value) ? value : ""
        end
      end
      raise BadRequest, "multipart part without a name" if name.nil?
      key = name.to_s
      if filename.nil?
        v = data.byteslice(off, n).to_s.force_encoding(Encoding::UTF_8)
        raise BadRequest, "invalid UTF-8 in multipart field #{key[0, 60]}" unless v.valid_encoding?
        m.fields[key] = v == Params::NULL ? Params::NULL_TEXT : v # never nil from a form
        return
      end
      # An empty file input: browsers send filename="" and no bytes.
      return if filename.to_s.empty? && n == 0
      fname = UploadedFile.sanitize_filename(filename.to_s)
      ct = ctype.empty? ? "application/octet-stream" : ctype
      if n > mem
        tmp = UploadedFile.temp_path
        # Created exclusively and private (0600): /tmp is shared, and an
        # upload is the user's data.
        File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(data.byteslice(off, n).to_s) }
        m.files << UploadedFile.new(key, fname, ct, nil, tmp, n)
      else
        m.files << UploadedFile.new(key, fname, ct, data.byteslice(off, n).to_s, nil, n)
      end
    end

    # "type/subtype" with optional printable-ASCII parameters, nothing else.
    #: (String) -> bool
    def self.media_type?(v)
      # (\# : a bare "#$&" in a regexp literal interpolates $&, dropping
      # those three characters and compiling the pattern again on every
      # call -- memory the runtime never gives back)
      v.bytesize <= 255 && v.match?(/\A[A-Za-z0-9!\#$&^_.+\-]+\/[A-Za-z0-9!\#$&^_.+\-]+( *;[ -~]*)?\z/)
    end

    # form-data; name="post[title]"; filename="a \"b\".txt"; filename*=UTF-8''%E2%9C%93.txt
    #: (String) -> Hash[String, String]
    def self.disposition_params(value)
      out = Params.table
      i = value.index(";")
      return out if i.nil?
      n = value.length
      while i < n
        i += 1 while i < n && (value[i] == ";" || value[i] == " " || value[i] == "\t")
        eq = value.index("=", i)
        break if eq.nil?
        pname = value[i, eq - i].to_s.strip.downcase
        i = eq + 1
        v = +""
        if i < n && value[i] == "\""
          i += 1
          while i < n && value[i] != "\""
            if value[i] == "\\" && i + 1 < n
              i += 1
            end
            v << value[i].to_s
            i += 1
          end
          i += 1
        else
          semi = value.index(";", i) || n
          v = value[i, semi - i].to_s.strip
          i = semi
        end
        if pname == "filename*"
          # RFC 5987: charset'lang'percent-encoded
          q = v.index("'")
          q2 = q ? v.index("'", q + 1) : nil
          v = Multipart.pct_decode(v[(q2 + 1)..].to_s) if q2
          next unless v.valid_encoding? # not UTF-8: keep the plain filename= instead
        elsif pname == "filename" || pname == "name"
          # HTML's encoding of ", CR and LF in names.
          v = v.gsub("%22", "\"").gsub("%0D", "\r").gsub("%0A", "\n") if v.include?("%")
        end
        out[pname] = v
      end
      out
    end

    #: (String) -> String
    def self.pct_decode(s)
      out = "".b
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i)
        # (bytes tested one by one: a two-byte slice can split a UTF-8
        # character, and matching a regexp on it raised ArgumentError -- a
        # 500 for a filename* such as "%9" followed by "\u0328")
        if c == 37 && i + 2 < n && Params.hex?(s.getbyte(i + 1)) && Params.hex?(s.getbyte(i + 2))
          out << s.byteslice(i + 1, 2).to_s.to_i(16).chr
          i += 3
        else
          out << c.chr
          i += 1
        end
      end
      out.force_encoding(Encoding::UTF_8)
    end
  end
end
