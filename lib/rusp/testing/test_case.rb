# Rusp::TestCase and Rusp::IntegrationTest -- app tests compiled by
# Spinel into one test binary (`rusp test`), with Minitest's assertions
# and integration tests that send requests to the app:
#
#   class NotesTest < Rusp::IntegrationTest
#     def test_create
#       post "/notes", params: { note: { title: "Hello" } }
#       assert_response :redirect
#       follow_redirect!
#       assert_select_text "Note was successfully created."
#     end
#   end
#
# Requests run in process: no sockets. Each one is written out as HTTP
# bytes, parsed by the real parser, dispatched with Rusp::APP.call and
# the Response serialized the way the server would put it on the wire, so
# a test exercises the same code a client does. Cookies (and so the
# signed session and flash) carry across requests of one test.
#
# Spinel has no runtime reflection: `rusp test` reads the `def test_`
# lines of test/**/*_test.rb and generates the code that instantiates
# each class and calls each test method by name (tmp/rusp/test_main.rb).
module Rusp
  class AssertionFailed < StandardError; end
  class TestSkipped < StandardError; end

  # Where the running test is. `rusp test` prefixes each assertion line of
  # the copied test sources with `$rusp_at = "file:line";`, since a
  # compiled program's backtrace names only the frame that raised.
  $rusp_at = ""
  $rusp_assertions = 0

  class TestCase
    # setup and teardown, private ones too (called from inside the test)
    def rusp_run_setup
      setup
    end

    def rusp_run_teardown
      teardown
    end

    # Override in a test class.
    def setup; end
    def teardown; end

    # ---- time (travel_to, travel, freeze_time) ----------------------------

    # travel_to(Time.new(2026, 1, 1)) { ... } / travel_to(date): Time.now is
    # that time (to the second) until travel_back.
    def travel_to(time, with_usec: false)
      t = time.is_a?(Time) ? time : (time.respond_to?(:to_time) ? time.to_time : Time.at(time.to_i))
      $rusp_time_frozen = with_usec ? t : Time.at(t.to_i)
      return nil unless block_given?
      begin
        yield
      ensure
        $rusp_time_frozen = nil
      end
    end

    # travel(2.days) { ... }: that far ahead of now, frozen there.
    def travel(duration, with_usec: false, &blk)
      travel_to(Time.now + duration, with_usec: with_usec, &blk)
    end

    def freeze_time(with_usec: false, &blk)
      travel_to(Time.now, with_usec: with_usec, &blk)
    end

    def travel_back
      $rusp_time_frozen = nil
      nil
    end
    alias unfreeze_time travel_back

    # ---- assertions ---------------------------------------------------------

    def assert(cond, msg = nil)
      $rusp_assertions += 1
      raise AssertionFailed, (msg || "Expected #{cond.inspect} to be truthy.").to_s unless cond
      true
    end

    def refute(cond, msg = nil)
      $rusp_assertions += 1
      raise AssertionFailed, (msg || "Expected #{cond.inspect} to be falsy.").to_s if cond
      true
    end

    def flunk(msg = "Epic fail!")
      $rusp_assertions += 1
      raise AssertionFailed, msg.to_s
    end

    def skip(msg = "Skipped")
      raise TestSkipped, msg.to_s
    end

    def assert_equal(expected, actual, msg = nil)
      ok = expected == actual
      assert(ok, msg || "Expected: #{expected.inspect}\n       Actual: #{actual.inspect}")
    end

    def refute_equal(expected, actual, msg = nil)
      ok = expected == actual
      refute(ok, msg || "Expected #{actual.inspect} to not be equal to #{expected.inspect}.")
    end

    def assert_nil(v, msg = nil)
      assert(v.nil?, msg || "Expected #{v.inspect} to be nil.")
    end

    def refute_nil(v, msg = nil)
      refute(v.nil?, msg || "Expected #{v.inspect} to not be nil.")
    end

    def assert_includes(collection, obj, msg = nil)
      assert(collection.include?(obj), msg || "Expected #{Testing.short(collection.inspect)} to include #{obj.inspect}.")
    end

    def refute_includes(collection, obj, msg = nil)
      refute(collection.include?(obj), msg || "Expected #{Testing.short(collection.inspect)} to not include #{obj.inspect}.")
    end

    def assert_match(pattern, text, msg = nil)
      s = text.to_s
      ok = pattern.is_a?(Regexp) ? pattern.match?(s) : s.include?(pattern.to_s)
      assert(ok, msg || "Expected #{pattern.inspect} to match #{Testing.short(s.inspect)}.")
    end

    def refute_match(pattern, text, msg = nil)
      s = text.to_s
      ok = pattern.is_a?(Regexp) ? pattern.match?(s) : s.include?(pattern.to_s)
      refute(ok, msg || "Expected #{pattern.inspect} to not match #{Testing.short(s.inspect)}.")
    end

    def assert_empty(obj, msg = nil)
      assert(obj.empty?, msg || "Expected #{Testing.short(obj.inspect)} to be empty.")
    end

    def refute_empty(obj, msg = nil)
      refute(obj.empty?, msg || "Expected #{Testing.short(obj.inspect)} to not be empty.")
    end

    def assert_in_delta(expected, actual, delta = 0.001, msg = nil)
      d = (expected.to_f - actual.to_f).abs
      assert(d <= delta.to_f, msg || "Expected |#{expected} - #{actual}| (#{d}) to be <= #{delta}.")
    end

    def assert_predicate(obj, ok, msg = nil)
      assert(ok, msg || "Expected #{obj.inspect} to satisfy the predicate.")
    end

    # assert_raises(Rusp::RecordNotFound) { Note.find(0) } -> the error
    def assert_raises(klass = StandardError, msg = nil)
      $rusp_assertions += 1
      begin
        yield
      rescue => e
        return e if e.is_a?(klass)
        raise e if e.is_a?(AssertionFailed) || e.is_a?(TestSkipped)
        raise AssertionFailed, (msg || "#{klass.name} expected but #{e.class.name} was raised: #{e.message}").to_s
      end
      raise AssertionFailed, (msg || "#{klass.name} expected but nothing was raised.").to_s
    end

    def assert_nothing_raised
      $rusp_assertions += 1
      yield
    end

    # assert_difference with a lambda (Spinel has no eval):
    #   assert_difference(-> { Note.count }) { post "/notes", params: ... }
    #   assert_difference(-> { Note.count }, -1) { ... }
    def assert_difference(expr, difference = 1, msg = nil)
      before = expr.call
      r = yield
      after = expr.call
      assert_equal(before + difference, after, msg || "Expected a change of #{difference} (#{before} -> #{after}).")
      r
    end

    def assert_no_difference(expr, msg = nil)
      before = expr.call
      r = yield
      after = expr.call
      assert_equal(before, after, msg || "Expected no change (#{before} -> #{after}).")
      r
    end

    # Several expressions at once (`assert_difference ["A.count", "B.count"]`,
    # which `rusp test` turns into one lambda answering an Array): each
    # element must change by `difference`.
    def assert_differences(expr, difference = 1, msg = nil)
      before = expr.call
      r = yield
      after = expr.call
      before.each_with_index do |b, i|
        assert_equal(b + difference, after[i], msg || "Expected a change of #{difference} in expression #{i + 1} (#{b} -> #{after[i]}).")
      end
      r
    end

    # assert_changes(-> { post.title }) { ... }, with from: / to: (rusp test
    # turns a string expression into the lambda)
    def assert_changes(expr, msg = nil, from: nil, to: nil)
      before = expr.call
      r = yield
      after = expr.call
      refute(before == after, msg || "Expected #{before.inspect} to change.")
      assert(from == before, msg || "Expected the value to change from #{from.inspect}, but it was #{before.inspect}.") unless from.nil?
      assert(to == after, msg || "Expected the value to change to #{to.inspect}, but it is #{after.inspect}.") unless to.nil?
      r
    end

    def assert_no_changes(expr, msg = nil)
      before = expr.call
      r = yield
      after = expr.call
      assert(before == after, msg || "Expected #{before.inspect} not to change, but it is now #{after.inspect}.")
      r
    end

    # ---- the rest of the assertion set (and its assert_not_* spellings) ----

    def assert_not(cond, msg = nil);                 refute(cond, msg); end
    def assert_not_nil(v, msg = nil);                refute_nil(v, msg); end
    def assert_not_equal(exp, act, msg = nil);       refute_equal(exp, act, msg); end
    def assert_not_includes(coll, obj, msg = nil);   refute_includes(coll, obj, msg); end
    def assert_not_empty(obj, msg = nil);            refute_empty(obj, msg); end
    def assert_no_match(pattern, text, msg = nil);   refute_match(pattern, text, msg); end

    def refute_in_delta(expected, actual, delta = 0.001, msg = nil)
      d = (expected.to_f - actual.to_f).abs
      refute(d <= delta.to_f, msg || "Expected |#{expected} - #{actual}| (#{d}) to be > #{delta}.")
    end

    def assert_in_epsilon(expected, actual, epsilon = 0.001, msg = nil)
      assert_in_delta(expected, actual, [expected.to_f.abs, actual.to_f.abs].min * epsilon.to_f, msg)
    end

    def assert_same(expected, actual, msg = nil)
      assert(expected.equal?(actual), msg || "Expected #{actual.inspect} to be the same object as #{expected.inspect}.")
    end

    def refute_same(expected, actual, msg = nil)
      refute(expected.equal?(actual), msg || "Expected #{actual.inspect} to not be the same object as #{expected.inspect}.")
    end

    def assert_kind_of(klass, obj, msg = nil)
      assert(obj.is_a?(klass), msg || "Expected #{obj.inspect} to be a kind of #{klass.name}, not #{obj.class.name}.")
    end

    def refute_kind_of(klass, obj, msg = nil)
      refute(obj.is_a?(klass), msg || "Expected #{obj.inspect} to not be a kind of #{klass.name}.")
    end

    def assert_instance_of(klass, obj, msg = nil)
      assert(obj.class == klass, msg || "Expected #{obj.inspect} to be an instance of #{klass.name}, not #{obj.class.name}.")
    end

    def refute_instance_of(klass, obj, msg = nil)
      refute(obj.class == klass, msg || "Expected #{obj.inspect} to not be an instance of #{klass.name}.")
    end

    def assert_path_exists(path, msg = nil)
      assert(File.exist?(path.to_s), msg || "Expected path '#{path}' to exist.")
    end

    def refute_path_exists(path, msg = nil)
      refute(File.exist?(path.to_s), msg || "Expected path '#{path}' to not exist.")
    end

    # assert_operator / assert_predicate / assert_respond_to with a Symbol
    # are rewritten by `rusp test` into the call itself (Spinel calls
    # methods by name only at compile time); these take its result.
    def assert_operated(ok, a, op, b, msg = nil)
      assert(ok, msg || "Expected #{a.inspect} to be #{op} #{b.inspect}.")
    end

    def refute_operated(ok, a, op, b, msg = nil)
      refute(ok, msg || "Expected #{a.inspect} to not be #{op} #{b.inspect}.")
    end

    def refute_predicate(obj, ok, msg = nil)
      refute(ok, msg || "Expected #{obj.inspect} to not satisfy the predicate.")
    end

    def assert_responds(obj, ok, name, msg = nil)
      assert(ok, msg || "Expected #{obj.inspect} (#{obj.class.name}) to respond to ##{name}.")
    end

    def refute_responds(obj, ok, name, msg = nil)
      refute(ok, msg || "Expected #{obj.inspect} to not respond to ##{name}.")
    end

    def assert_throws(tag, msg = nil)
      $rusp_assertions += 1
      thrown = true
      catch(tag) do
        yield
        thrown = false
      end
      raise AssertionFailed, (msg || "Expected #{tag.inspect} to have been thrown.").to_s unless thrown
      true
    end

    def pass(_msg = nil)
      $rusp_assertions += 1
      true
    end

    # A counter for unique test data: "user-1@example.com", "user-2@...".
    def sequence(name = "seq")
      $rusp_sequence += 1
      "#{name}-#{$rusp_sequence}"
    end
  end
  $rusp_sequence = 0

  # What a test sees of a response: parsed back from the exact bytes the
  # server would have written.
  class TestResponse
    attr_reader :status #: Integer
    attr_reader :body #: String
    attr_reader :headers #: Hash[String, String]
    attr_reader :set_cookies #: Array[String]

    #: (String, bool) -> void
    def initialize(wire, head_only)
      @headers = Params.table
      @set_cookies = [""]
      @set_cookies.pop
      e = wire.index("\r\n\r\n") || wire.bytesize
      head = wire.byteslice(0, e).to_s
      lines = head.split("\r\n")
      @status = lines[0].to_s.split(" ")[1].to_s.to_i
      i = 1
      while i < lines.size
        line = lines[i].to_s
        c = line.index(":")
        if c
          k = line[0, c].to_s.downcase
          v = line[(c + 1)..].to_s.strip
          if k == "set-cookie"
            @set_cookies << v
          else
            @headers[k] = v
          end
        end
        i += 1
      end
      @body = head_only ? "" : wire.byteslice(e + 4, wire.bytesize - e - 4).to_s.force_encoding(Encoding::UTF_8)
    end

    #: () -> String
    def content_type
      @headers["content-type"].to_s
    end

    #: () -> String
    def location
      @headers["location"].to_s
    end

    def [](name)
      @headers[name.to_s.downcase]
    end

    def successful?;   @status >= 200 && @status < 300; end
    def redirect?;     @status >= 300 && @status < 400; end
    def not_found?;    @status == 404; end
    def client_error?; @status >= 400 && @status < 500; end
    def server_error?; @status >= 500; end
  end

  # Integration tests: a session of requests against the app.
  class IntegrationTest < TestCase
    DATE_LINES = "Server: Rusp\r\nDate: Thu, 01 Jan 2026 00:00:00 GMT\r\n"

    def response
      r = @rusp_response
      raise AssertionFailed, "no request has been made yet" if r.nil?
      r
    end

    def status;  response.status; end
    def body;    response.body; end
    def headers; response.headers; end

    # The cookie jar the next request sends (name => raw value).
    def cookies
      @rusp_cookies ||= Testing.string_table
    end

    # A cookie the app reads with cookies.signed[name] (a session token a
    # test signs a user in with, without the sign-in form).
    def set_signed_cookie(name, value)
      cookies[name] = Cookies.escape(Cookies.signed_value(name, value.to_s, 0))
    end

    # Forget cookies (and so the session): a new visitor.
    def reset!
      @rusp_cookies = Testing.string_table
      @rusp_response = nil
    end

    # `as: :json` encodes the request as integration tests send it: the
    # path gets the .json format, Accept is application/json, and the
    # params of a POST, PATCH, PUT or DELETE go as a JSON body.
    # `xhr: true` sends X-Requested-With: XMLHttpRequest.
    def get(path, params: nil, headers: nil, as: nil, xhr: false)
      rusp_request("GET", path, params, nil, headers, false, as.to_s, xhr)
    end

    def head(path, params: nil, headers: nil, as: nil, xhr: false)
      rusp_request("HEAD", path, params, nil, headers, false, as.to_s, xhr)
    end

    def post(path, params: nil, json: nil, headers: nil, csrf: true, as: nil, xhr: false)
      rusp_request("POST", path, params, json, headers, csrf, as.to_s, xhr)
    end

    def patch(path, params: nil, json: nil, headers: nil, csrf: true, as: nil, xhr: false)
      rusp_request("PATCH", path, params, json, headers, csrf, as.to_s, xhr)
    end

    def put(path, params: nil, json: nil, headers: nil, csrf: true, as: nil, xhr: false)
      rusp_request("PUT", path, params, json, headers, csrf, as.to_s, xhr)
    end

    def delete(path, params: nil, json: nil, headers: nil, csrf: true, as: nil, xhr: false)
      rusp_request("DELETE", path, params, json, headers, csrf, as.to_s, xhr)
    end

    def follow_redirect!
      loc = response.location
      raise AssertionFailed, "not a redirect (status #{response.status})" if loc.empty? || !response.redirect?
      get(Testing.path_of(loc))
    end

    # The decoded signed session of this visitor (String => String).
    def session
      Testing.session_data(cookies["_rusp_session"].to_s)
    end

    def flash_notice
      Testing.flash_value(session, "notice")
    end

    # flash[:notice] after a request, as integration tests read it:
    # the messages the last response set.
    def flash
      TestFlash.new(session["_flash"].to_s)
    end

    # ---- response assertions ---------------------------------------------------

    # assert_response :success | :redirect | :missing | :error | :created | 201
    def assert_response(expected, msg = nil)
      st = response.status
      ok = Testing.status_matches?(expected, st)
      detail = st >= 400 ? "\n       Body: #{Testing.short(response.body)}" : ""
      detail = "\n       Location: #{response.location}" if response.redirect?
      assert(ok, msg || "Expected response to be #{expected.inspect}, but was #{st}.#{detail}")
    end

    def assert_redirected_to(target, msg = nil)
      $rusp_assertions += 1
      unless response.redirect?
        raise AssertionFailed, (msg || "Expected a redirect to #{target}, but the status was #{response.status}.").to_s
      end
      want = Testing.path_of(target.to_s)
      got = Testing.path_of(response.location)
      assert(want == got, msg || "Expected a redirect to #{want.inspect}, but it went to #{got.inspect}.")
    end

    # assert_select "h1", "Notes" | assert_select "li.note", 3 |
    # assert_select "form input[name='note[title]']", count: 1 |
    # assert_select "p", text: "Saved" | minimum: / maximum: | false
    # (none): CSS selectors of tags, #id, .class and [attr] / [attr="v"],
    # with descendant (space) and child (>) combinators, on the last
    # response's HTML. Answers the matching elements' texts.
    # With `?` in the selector, the next arguments are its values, as in
    # e.g. assert_select "a[href=?]", post_path(@post), "Edit".
    def assert_select(selector, equality = nil, msg = nil, *more, count: nil, minimum: nil, maximum: nil, text: nil)
      sel = selector.to_s
      if sel.include?("?")
        vals = [equality, msg] + more
        k = 0
        out = +""
        sel.each_char do |ch|
          if ch == "?" && k < vals.size
            out << "\"" << vals[k].to_s.gsub("\"", "\\\"") << "\""
            k += 1
          else
            out << ch
          end
        end
        sel = out
        equality = vals[k]
        msg = vals[k + 1]
      end
      doc = HTMLDoc.new(response.body)
      found = doc.select_css(sel)
      texts = found.map { |t| doc.text(t) }
      want_text = text
      want_count = count
      case equality
      when String, Regexp then want_text = equality
      when Integer then want_count = equality
      when Range then (minimum = equality.min; maximum = equality.max)
      when false then want_count = 0
      when true then minimum = 1
      end
      matched = texts
      unless want_text.nil?
        matched = texts.select { |t| want_text.is_a?(Regexp) ? want_text.match?(t) : t.strip == want_text.to_s.strip }
      end
      n = matched.size
      what = "#{selector.inspect}#{want_text.nil? ? "" : " with text #{want_text.inspect}"}"
      if !want_count.nil?
        assert(n == want_count.to_i, msg || "Expected #{want_count} element(s) matching #{what}, found #{n}.")
      elsif !minimum.nil? || !maximum.nil?
        assert(n >= minimum.to_i, msg || "Expected at least #{minimum} element(s) matching #{what}, found #{n}.") unless minimum.nil?
        assert(n <= maximum.to_i, msg || "Expected at most #{maximum} element(s) matching #{what}, found #{n}.") unless maximum.nil?
      else
        assert(n > 0, msg || "Expected at least 1 element matching #{what}, found #{n}.#{want_text.nil? ? "" : " Texts: #{Testing.short(texts.inspect)}"}")
      end
      matched
    end

    def assert_dom(selector, equality = nil, msg = nil, count: nil, minimum: nil, maximum: nil, text: nil)
      assert_select(selector, equality, msg, count: count, minimum: minimum, maximum: maximum, text: text)
    end

    def assert_not_dom(selector, msg = nil)
      assert_select(selector, false, msg)
    end

    # The page's text (tags stripped, entities decoded) contains `text`.
    def assert_select_text(text, msg = nil)
      t = Testing.page_text(response.body)
      assert(t.include?(text.to_s), msg || "Expected the page to contain #{text.to_s.inspect}.\n       Text: #{Testing.short(t)}")
    end

    def refute_select_text(text, msg = nil)
      t = Testing.page_text(response.body)
      refute(t.include?(text.to_s), msg || "Expected the page to not contain #{text.to_s.inspect}.")
    end

    # The body contains this exact HTML/text.
    def assert_body_includes(text, msg = nil)
      assert_includes(response.body, text.to_s, msg)
    end

    # JSON.parse of the body.
    def json_response
      JSON.parse(response.body)
    end

    def assert_json_content_type
      assert_match("application/json", response.content_type)
    end

    def assert_header(name, value = nil)
      v = response[name]
      if value.nil?
        assert(!v.nil?, "Expected a #{name} header.")
      else
        assert_equal(value.to_s, v.to_s, "Expected header #{name}: #{value}")
      end
    end

    # ---- the in-process client -------------------------------------------------

    def rusp_request(verb, path, params, json, extra, csrf, as = "", xhr = false)
      target = Testing.path_of(path.to_s) # (a URL helper's full URL: its path)
      body = ""
      ctype = ""
      accept = ""
      if as == "json"
        target = Testing.with_format(target, "json")
        accept = "application/json"
        json = params if json.nil? && !params.nil? && verb != "GET" && verb != "HEAD"
      end
      if !json.nil?
        body = json.is_a?(String) ? json : JSON.generate(json)
        ctype = "application/json"
      elsif params.is_a?(String) # an encoded form body (system tests)
        body = params
        ctype = "application/x-www-form-urlencoded"
      elsif !params.nil?
        enc = Testing.encode_params(params)
        if verb == "GET" || verb == "HEAD"
          target = target + (target.include?("?") ? "&" : "?") + enc unless enc.empty?
        else
          body = enc
          ctype = "application/x-www-form-urlencoded"
        end
      end
      jar = cookies
      if csrf && verb != "GET" && verb != "HEAD"
        # Pass the real CSRF check: the token goes in the session cookie
        # and in the X-CSRF-Token header, as a browser page's JS would send.
        tok = Testing.ensure_csrf(jar)
        extra_csrf = tok
      else
        extra_csrf = ""
      end
      head = +"#{verb} #{target} HTTP/1.1\r\n"
      # One Host field (a second one is a 400): the test's own, or the default.
      own_host = false
      extra.each { |k, _v| own_host = true if k.to_s.downcase == "host" } if extra
      head << "Host: www.example.com\r\n" unless own_host
      head << "Content-Type: #{ctype}\r\n" unless ctype.empty?
      head << "Content-Length: #{body.bytesize}\r\n" unless body.empty?
      head << "X-CSRF-Token: #{extra_csrf}\r\n" unless extra_csrf.empty?
      own_accept = false
      extra.each { |k, _v| own_accept = true if k.to_s.downcase == "accept" } if extra
      head << "Accept: #{accept}\r\n" unless accept.empty? || own_accept
      head << "X-Requested-With: XMLHttpRequest\r\n" if xhr
      sent = jar.reject { |_k, v| v.empty? } # (a deleted cookie stays in the jar as "", not sent)
      unless sent.empty?
        head << "Cookie: " << sent.map { |k, v| "#{k}=#{v}" }.join("; ") << "\r\n"
      end
      if extra
        extra.each { |k, v| head << k.to_s << ": " << v.to_s << "\r\n" }
      end
      head << "\r\n"
      wire_in = (head + body).b
      parser = Parser.new(1 << 30, 1 << 30)
      req = parser.parse(wire_in, 0)
      raise AssertionFailed, "the test built a request the parser refused (status #{parser.status}): #{head.inspect}" if req.nil?
      res = Rusp::APP.call(req)
      res.materialize_stream unless res.stream.nil? # a streamed body, run to its end
      out = +"".b
      res.write_to(out, DATE_LINES, true, verb == "HEAD")
      tr = TestResponse.new(out, verb == "HEAD")
      tr.set_cookies.each { |c| Testing.store_cookie(jar, c) }
      @rusp_response = tr
      @rusp_current_url = target
      tr
    end
  end

  # The flash of the last response (IntegrationTest#flash): flash[:notice] / flash["alert"].
  class TestFlash
    def initialize(raw)
      @h = Params.table
      return if raw.empty?
      begin
        parsed = JSON.parse(raw)
        parsed.each { |k, v| @h[k.to_s] = v.to_s } if parsed.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end
    end

    def [](k); @h[k.to_s]; end
    def key?(k); @h.key?(k.to_s); end
    def empty?; @h.empty?; end
    def notice; @h["notice"]; end
    def alert; @h["alert"]; end
    def to_h; @h; end
  end

  module Testing
    # The path with a format (/articles -> /articles.json), as a request path
    # request encoder adds it: not when the last segment has an extension.
    #: (String, String) -> String
    def self.with_format(target, fmt)
      q = target.index("?")
      path = q.nil? ? target : target[0, q].to_s
      rest = q.nil? ? "" : target[q..].to_s
      last = path.split("/").last.to_s
      return target if last.include?(".")
      path + "." + fmt + rest
    end

    #: () -> Hash[String, String]
    def self.string_table
      Params.table
    end

    #: (String) -> String
    def self.short(s)
      s.size > 600 ? s[0, 600].to_s + "..." : s
    end

    # "http://www.example.com/notes/1?x" -> "/notes/1?x"
    #: (String) -> String
    def self.path_of(url)
      u = url
      if u.start_with?("http://") || u.start_with?("https://")
        rest = u[(u.index("//").to_i + 2)..].to_s
        slash = rest.index("/")
        return slash ? rest[slash..].to_s : "/"
      end
      u
    end

    def self.status_matches?(expected, st)
      case expected
      when :success then st >= 200 && st < 300
      when :redirect then st >= 300 && st < 400
      when :missing then st == 404
      when :error then st >= 500
      when Integer then st == expected
      else
        code = Rusp.status_code(expected)
        code >= 0 && code == st
      end
    end

    # { note: { title: "x" }, tags: ["a", "b"] } -> "note[title]=x&tags[]=a&tags[]=b"
    def self.encode_params(params)
      parts = [""]
      parts.pop
      encode_into(params, "", parts)
      parts.join("&")
    end

    def self.encode_into(v, prefix, parts)
      if v.is_a?(Hash)
        v.each do |k, x|
          key = prefix.empty? ? k.to_s : "#{prefix}[#{k}]"
          encode_into(x, key, parts)
        end
      elsif v.is_a?(Array)
        v.each { |x| encode_into(x, "#{prefix}[]", parts) }
      elsif v.nil?
        parts << Params.escape(prefix) + "="
      else
        parts << Params.escape(prefix) + "=" + Params.escape(v.to_s)
      end
    end

    # Applies one Set-Cookie line to the jar. A deleted cookie (Max-Age=0)
    # reads as "" afterwards (`assert_empty cookies[:session_id]` after
    # signing out), and is not sent.
    #: (Hash[String, String], String) -> void
    def self.store_cookie(jar, line)
      first = line.split(";").first.to_s
      eq = first.index("=")
      return if eq.nil?
      name = first[0, eq].to_s.strip
      value = first[(eq + 1)..].to_s
      jar[name] = line.include?("Max-Age=0") ? "" : value
    end

    # The session cookie's data, verified with the app's secret.
    #: (String) -> Hash[String, String]
    # The session cookie is read and written with the framework's own
    # sealing (Rusp.encrypt_message / decrypt_message, as Session does),
    # so tests never carry a second copy of the cookie format.
    def self.session_data(raw)
      out = Params.table
      return out if raw.empty?
      plain = Rusp.decrypt_message(Params.unescape(raw), "cookie:" + Session::COOKIE)
      return out if plain.nil?
      pair = Rusp.unwrap_value(plain)
      return out if pair.nil?
      begin
        parsed = JSON.parse(pair[0].to_s)
        parsed.each { |k, x| out[k.to_s] = x.to_s } if parsed.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end
      out
    end

    #: (Hash[String, String]) -> String
    def self.session_cookie(data)
      Rusp.encrypt_message(Rusp.wrap_value(JSON.generate(data), 0), "cookie:" + Session::COOKIE)
    end

    # The session's CSRF token, minting one (into the cookie) if needed.
    #: (Hash[String, String]) -> String
    def self.ensure_csrf(jar)
      data = session_data(jar["_rusp_session"].to_s)
      tok = data["_csrf_token"]
      return tok if tok && !tok.empty?
      t = SecureRandom.urlsafe_base64(32)
      data["_csrf_token"] = t
      jar["_rusp_session"] = session_cookie(data)
      t
    end

    def self.flash_value(session, key)
      raw = session["_flash"]
      return nil if raw.nil?
      h = JSON.parse(raw)
      h.is_a?(Hash) ? h[key] : nil
    rescue JSON::ParserError
      nil
    end

    # Visible text of an HTML page, whitespace collapsed.
    #: (String) -> String
    def self.page_text(html)
      t = html.gsub(/<script\b.*?<\/script>/m, " ").gsub(/<style\b.*?<\/style>/m, " ").gsub(/<[^>]*>/, " ")
      t = t.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", "\"").gsub("&#39;", "'").gsub("&nbsp;", " ").gsub("&amp;", "&")
      t.gsub(/\s+/, " ").strip
    end
  end

  # Runs the generated test list; prints progress and a summary, Minitest
  # style. Exit status is 0 only when every test passed.
  class TestRunner
    attr_reader :failures

    #: (Array[String]) -> void
    def initialize(argv)
      @names = [""]
      @names.pop
      @files = [""]
      @files.pop
      @verbose = false
      @seed = -1
      i = 0
      while i < argv.size
        a = argv[i].to_s
        if a == "--seed" || a == "-s"
          i += 1
          @seed = argv[i].to_s.to_i
        elsif a.start_with?("--seed=")
          @seed = a.delete_prefix("--seed=").to_i
        elsif a == "-n" || a == "--name"
          i += 1
          @names << argv[i].to_s
        elsif a.start_with?("--name=")
          @names << a.delete_prefix("--name=")
        elsif a == "-v" || a == "--verbose"
          @verbose = true
        elsif !a.empty?
          @files << a
        end
        i += 1
      end
      @runs = 0
      @failures = 0
      @errors = 0
      @skips = 0
      @reports = [""]
      @reports.pop
      @t0 = Native.rusp_now_ms
      @col = 0
      @seed = ((@t0 * 7919) % 65_536).to_i if @seed < 0
      puts "Run options: --seed #{@seed}"
    end

    # The order the tests run in: 0...n shuffled by the seed (a 31-bit LCG,
    # the same order for the same seed and test list), as Minitest
    # randomizes; --seed N repeats a run.
    #: (Integer) -> Array[Integer]
    def run_order(n)
      list = (0...n).to_a
      x = (@seed & 0x7fffffff) | 1
      i = n - 1
      while i > 0
        x = (x * 1_103_515_245 + 12_345) & 0x7fffffff
        j = x % (i + 1)
        list[i], list[j] = list[j], list[i]
        i -= 1
      end
      list
    end

    # Whether a test passes the command line's filters: file paths (with an
    # optional :line of the def) and -n names (substring, or /regexp/).
    #: (String, String, String, Integer) -> bool
    def selected?(klass, name, file, line)
      unless @files.empty?
        hit = false
        @files.each do |f|
          c = f.rindex(":")
          if c && f[(c + 1)..].to_s.match?(/\A\d+\z/)
            hit = true if file.end_with?(f[0, c].to_s.delete_prefix("./")) && f[(c + 1)..].to_s.to_i == line
          elsif file.end_with?(f.delete_prefix("./")) || file.start_with?(f.delete_prefix("./"))
            hit = true
          end
        end
        return false unless hit
      end
      return true if @names.empty?
      full = klass + "#" + name
      @names.any? do |n|
        if n.start_with?("/") && n.end_with?("/") && n.size > 2
          Regexp.new(n[1, n.size - 2].to_s).match?(full)
        else
          full.include?(n)
        end
      end
    end

    def run(t, klass, name, loc)
      @runs += 1
      $rusp_at = ""
      t0 = Native.rusp_now_ms
      outcome = "."
      begin
        begin
          t.rusp_run_setup # (private too: a `teardown do` block after `private`)
          yield
        ensure
          t.rusp_run_teardown
          $rusp_time_frozen = nil # (a travel_to ends with its test)
        end
      rescue AssertionFailed => e
        outcome = "F"
        @failures += 1
        report("Failure", klass, name, loc, e.message.to_s, "")
      rescue TestSkipped => e
        outcome = "S"
        @skips += 1
        @reports << "  #{@reports.size + 1}) Skipped: #{klass}##{name} [#{loc}]\n     #{e.message}\n" if @verbose
      rescue => e
        outcome = "E"
        @errors += 1
        bt = (e.backtrace || []).first(4).join("\n       ")
        report("Error", klass, name, loc, "#{e.class.name}: #{e.message}", bt)
      end
      if @verbose
        puts "#{klass}##{name} = #{(Native.rusp_now_ms - t0)} ms = #{outcome}"
      else
        print outcome
        @col += 1
        if @col >= 72
          print "\n"
          @col = 0
        end
      end
      $stdout.flush
    end

    def report(kind, klass, name, loc, message, bt)
      at = $rusp_at
      where = at.empty? ? loc : at
      text = +"  #{@reports.size + 1}) #{kind}:\n#{klass}##{name} [#{where}]:\n#{message}\n"
      text << "     (test defined at #{loc})\n" unless at.empty? || at == loc
      text << "     raised at: #{bt}\n" unless bt.empty?
      @reports << text
    end

    # Prints the summary; answers the process exit status.
    def finish
      puts "" if @col > 0
      puts ""
      @reports.each { |r| puts r; puts "" }
      secs = (Native.rusp_now_ms - @t0) / 1000.0
      puts "Finished in #{secs.round(3)}s"
      puts "#{@runs} runs, #{$rusp_assertions} assertions, #{@failures} failures, #{@errors} errors, #{@skips} skips"
      $stdout.flush
      @failures + @errors > 0 ? 1 : 0
    end

    def ok?
      @failures + @errors == 0
    end
  end
end

require_relative "browser" # visit / fill_in / click_button (Rusp::SystemTest)

module Rusp
  class TestCase
    # `fixtures :all` and `parallelize(workers: ...)` in a test helper:
    # every fixture set is loaded before each test anyway, and the tests of
    # one program run in one process.
    def self.fixtures(*names)
      nil
    end

    def self.parallelize(workers: 0)
      nil
    end
  end

  class SystemTest
    # `driven_by :selenium, ...`: system tests drive the app in process,
    # with no browser, whatever the line asks for.
    def self.driven_by(*args, **options)
      nil
    end
  end
end

# The test base classes under the names an existing app's tests inherit
# (docs/migrating.md): the same classes, plain constant aliases.
module ActiveSupport
  TestCase = Rusp::TestCase
end

module Rusp
  # The cookie jar of ActionDispatch::TestRequest.create: a test signs a
  # cookie with it and puts the value in the session's jar, as
  # an authentication generator's SessionTestHelper does:
  #   ActionDispatch::TestRequest.create.cookie_jar.tap do |cookie_jar|
  #     cookie_jar.signed[:session_id] = Current.session.id
  #     cookies["session_id"] = cookie_jar[:session_id]
  #   end
  class TestCookieJar
    def initialize
      @values = Params.table
    end

    # The cookie's value as it goes on the wire.
    def [](name)
      @values[name.to_s]
    end

    def []=(name, value)
      @values[name.to_s] = Cookies.escape(value.to_s)
    end

    # jar.signed[:id] = 5: signed with the app's secret, as cookies.signed sets it.
    def signed
      TestSignedCookieJar.new(self)
    end

    def permanent
      self
    end

    def delete(name)
      @values.delete(name.to_s)
    end
  end

  class TestSignedCookieJar
    #: (Rusp::TestCookieJar) -> void
    def initialize(jar)
      @jar = jar
    end

    def []=(name, value)
      n = name.to_s
      @jar[n] = Cookies.signed_value(n, (value.is_a?(Hash) ? value[:value] : value).to_s)
    end

    def permanent
      self
    end
  end
end

module ActionDispatch
  IntegrationTest = Rusp::IntegrationTest
  SystemTestCase = Rusp::SystemTest

  # ActionDispatch::TestRequest.create.cookie_jar (Rusp::TestCookieJar).
  class TestRequest
    def self.create(env = nil)
      new
    end

    def initialize
      @cookie_jar = Rusp::TestCookieJar.new
    end

    def cookie_jar
      @cookie_jar
    end
  end
end

# (controller tests are integration tests: requests by path or URL helper,
# as the generated tests make them)
module ActionController
  TestCase = Rusp::IntegrationTest
end

module Minitest
  Test = Rusp::TestCase
end

# The test helper modules an app's tests include: Rusp's test case has
# their assertions already (assert_enqueued_jobs, assert_emails...).
module ActiveJob
  module TestHelper
    module TestQueueAdapter
    end
  end
end

module ActionMailer
  module TestHelper
  end
end

module ActionCable
  module TestHelper
  end
end

module ActiveSupport
  module Testing
    module TimeHelpers
    end
  end
end

# travel_to / travel / freeze_time :
# Time.now (and Time.current, Date.today) answer the traveled-to time, not
# moving, until travel_back or the end of the test.
$rusp_time_frozen = nil #: Time?

class Time
  class << self
    alias_method :rusp_real_now, :now

    def now
      f = $rusp_time_frozen
      f.nil? ? rusp_real_now : f
    end
  end
end

# The other base classes generated tests use (a mailer's, a job's, a
# channel's, a helper's): Rusp's test case, with its mail, job and
# broadcast assertions.
module ActionMailer
  TestCase = Rusp::TestCase
end

module ActiveJob
  TestCase = Rusp::TestCase
end

module ActionView
  TestCase = Rusp::TestCase
end

module ActionCable
  module Channel
    TestCase = Rusp::TestCase
  end

  module Connection
    TestCase = Rusp::TestCase
  end

  TestCase = Rusp::TestCase
end
