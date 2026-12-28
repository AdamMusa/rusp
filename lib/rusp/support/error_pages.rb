# Rusp's look for the pages it writes or shows itself: the welcome page's
# colours and animated name, and the error pages.
#
#   public/400.html, 404.html, 422.html, 500.html   what `rusp new` writes
#     (and `rusp check --fix` adds where they are missing): the app's own
#     files, served for those statuses when the app does not show errors
#     (production); edit them freely.
#   the development error pages                     lib/rusp/support/dev_errors.rb:
#     the same page with the details (the route list for a 404, the
#     exception and its backtrace for a 500).
#
# An error page is a plain, calm page in the welcome page's colours: the
# status and a short title side by side ("404 | Page not found"), one line
# of explanation, a link home. Each is one self-contained document: inline
# CSS, the system font stack, light and dark schemes, no script, nothing
# to fetch.
module Rusp
  module ErrorPages
    # [status, title, what to do]: the pages `rusp new` writes.
    PAGES = [["400", "Bad request", "The server could not understand the request. Check the address or the form, and try again."],
             ["404", "Page not found", "The page you were looking for doesn't exist. You may have mistyped the address, or the page may have moved."],
             ["422", "The change you wanted was rejected", "Maybe you tried to change something you don't have access to, or the form expired. Go back, reload the page and try again."],
             ["500", "Something went wrong", "We're sorry: the error has been logged and we'll look into it. Please try again in a moment."]]

    # The title and line of a status (for statuses without a page: its reason).
    #: (String) -> Array[String]
    def self.status_page(code)
      PAGES.each { |p| return p if p[0] == code }
      ["", "", ""]
    end

    # The name, letter by letter (see .word in WORD_CSS).
    WORD = "<span class=\"l1\" aria-hidden=\"true\">R</span><span class=\"l2\" aria-hidden=\"true\">u</span>" \
           "<span class=\"l3\" aria-hidden=\"true\">s</span><span class=\"l4\" aria-hidden=\"true\">p</span>"

    #: (String) -> String
    def self.esc(s)
      s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;")
    end

    # A whole page. detail is HTML placed under the message (the
    # development pages' route list or backtrace); comment, an HTML
    # comment naming the file (public pages).
    #: (String, String, String, String, String, String) -> String
    def self.document(code, title, text, detail, comment, nonce)
      n = nonce.empty? ? "" : " nonce=\"#{esc(nonce)}\""
      wide = detail.empty? ? "" : " wide"
      out = +"<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
      out << "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
      out << "<meta name=\"color-scheme\" content=\"light dark\">\n<meta name=\"robots\" content=\"noindex\">\n"
      out << "<title>#{esc(title)} (#{esc(code)})</title>\n"
      out << "<style#{n}>#{BASE_CSS}#{CSS}</style>\n</head>\n<body>\n"
      out << "<!-- #{comment} -->\n" unless comment.empty?
      out << "<main class=\"page\" id=\"rusp-error\">\n<div class=\"box#{wide}\">\n"
      out << "<h1 class=\"status\"><span class=\"code\">#{esc(code)}</span><span class=\"title\">#{esc(title)}</span></h1>\n"
      out << "<p class=\"text\">#{esc(text)}</p>\n" unless text.empty?
      out << detail
      out << "<p class=\"home\"><a href=\"/\">Go to the home page</a></p>\n" if detail.empty?
      out << "</div>\n</main>\n</body>\n</html>\n"
      out
    end

    # public/<code>.html as `rusp new` writes it.
    #: (String) -> String
    def self.public_page(code)
      p = status_page(code)
      document(code, p[1].to_s, p[2].to_s, "", "public/#{code}.html: this app's own page for #{code} responses (edit it freely)", "")
    end

    # The colours both the welcome page and the error pages use.
    BASE_CSS = <<~CSS
      :root{color-scheme:light dark;--bg:#fbf9f8;--text:#1c1917;--muted:#5f5753;--faint:#78706c;--line:#ebe5e2;--card:#fff;
      --code-bg:#f5f0ee;--accent:#be123c;--accent-soft:rgba(225,29,72,.07);--ring:#e11d48;--glow:rgba(244,63,94,.12);
      --shadow:0 1px 2px rgba(28,25,23,.04),0 6px 20px -12px rgba(28,25,23,.12)}
      @media (prefers-color-scheme:dark){:root{--bg:#0f0d0c;--text:#f5f5f4;--muted:#b4aca8;--faint:#958c88;--line:#2a2422;--card:#171413;
      --code-bg:#1d1918;--accent:#fb7185;--accent-soft:rgba(251,113,133,.1);--ring:#fb7185;--glow:rgba(244,63,94,.14);
      --shadow:0 1px 2px rgba(0,0,0,.4),0 10px 30px -18px rgba(0,0,0,.7)}}
      *,*::before,*::after{box-sizing:border-box}
      html{-webkit-text-size-adjust:100%;text-size-adjust:100%}
      body{margin:0;background:var(--bg);color:var(--text);font:16px/1.6 ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;-webkit-font-smoothing:antialiased}
      code,pre{font-family:ui-monospace,SFMono-Regular,"SF Mono",Menlo,Consolas,"Liberation Mono",monospace}
      a{color:var(--accent);text-underline-offset:3px}
      a:focus-visible,button:focus-visible{outline:2px solid var(--ring);outline-offset:3px;border-radius:10px}
    CSS

    # The animated name: each letter rises in after the one before it, one
    # moving gradient runs through all four, a soft glow breathes behind.
    # The gradient is painted inside each letter's box, which the tight
    # letter-spacing makes narrower than the glyph: each box is padded on
    # the right and below (and the padding taken back with a negative
    # margin, so the letters keep their places) so no glyph is cut off.
    WORD_CSS = <<~CSS
      .word{position:relative;display:inline-block;margin:0;padding:0 .06em .1em;font-size:clamp(5rem,15vw,9rem);line-height:1;letter-spacing:-.05em;font-weight:800;
      --g:linear-gradient(90deg,#881337,#e11d48 22%,#f97316 50%,#e11d48 78%,#881337);--sheen:rgba(255,255,255,.55)}
      .word::before{content:"";position:absolute;z-index:-1;left:50%;top:55%;width:150%;height:130%;transform:translate(-50%,-50%);border-radius:50%;
      background:radial-gradient(closest-side,rgba(244,63,94,.22),transparent);animation:glow 7s ease-in-out infinite alternate}
      .word span{display:inline-block;color:transparent;background-image:linear-gradient(105deg,transparent 42%,var(--sheen) 50%,transparent 58%),var(--g);
      background-size:9em 100%,4.5em 100%;background-repeat:repeat-x;-webkit-background-clip:text;background-clip:text;
      padding:0 .1em .14em 0;margin:0 -.1em -.14em 0;
      animation:rise 1.1s cubic-bezier(.16,.84,.3,1) both,flow 8s linear infinite}
      .word .l1{--x:0em;animation-delay:.05s,0s}
      .word .l2{--x:-.62em;animation-delay:.17s,0s}
      .word .l3{--x:-1.2em;animation-delay:.29s,0s}
      .word .l4{--x:-1.68em;animation-delay:.41s,0s}
      @keyframes rise{from{opacity:0;transform:translateY(.32em) scale(.94)}to{opacity:1;transform:none}}
      @keyframes flow{from{background-position:calc(var(--x) + 3em) 0,var(--x) 0}to{background-position:calc(var(--x) - 6em) 0,calc(var(--x) - 4.5em) 0}}
      @keyframes glow{from{opacity:.65;transform:translate(-50%,-50%) scale(.92)}to{opacity:1;transform:translate(-50%,-50%) scale(1.06)}}
      @media (prefers-color-scheme:dark){.word{--g:linear-gradient(90deg,#fb7185,#fda4af 22%,#fdba74 50%,#fda4af 78%,#fb7185);--sheen:rgba(255,255,255,.85)}
      .word::before{background:radial-gradient(closest-side,rgba(244,63,94,.2),transparent)}}
      @media (prefers-reduced-motion:reduce){*{transition:none!important}.word span,.word::before{animation:none}
      .word span{background-image:var(--g);background-size:4.5em 100%;background-position:var(--x) 0}}
    CSS

    # The error page itself, and the development pages' details.
    CSS = <<~CSS
      .page{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:48px 20px}
      .box{width:100%;max-width:36rem;text-align:center}
      .box.wide{max-width:960px;text-align:left}
      .status{display:flex;align-items:center;justify-content:center;gap:0;margin:0;font-size:1.25rem;line-height:1.4;font-weight:600;letter-spacing:-.01em}
      .wide .status{justify-content:flex-start}
      .status .code{padding-right:18px;margin-right:18px;border-right:1px solid var(--line);color:var(--faint);font-variant-numeric:tabular-nums;letter-spacing:.04em}
      .status .title{text-wrap:balance;text-align:left}
      .text{margin:14px auto 0;max-width:30rem;color:var(--muted);font-size:15px;text-wrap:pretty}
      .wide .text{margin-left:0;max-width:none}
      .home{margin:22px 0 0;font-size:15px}
      .home a{font-weight:500}
      .detail{margin:28px 0 0;text-align:left;border:1px solid var(--line);border-radius:12px;background:var(--card);overflow:hidden}
      .detail h2{margin:0;padding:12px 18px;border-bottom:1px solid var(--line);font-size:13.5px;font-weight:600;color:var(--muted)}
      .detail .msg{margin:0;padding:14px 18px;border-bottom:1px solid var(--line);font:600 14.5px/1.55 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;overflow-wrap:anywhere;white-space:pre-wrap}
      .detail pre{margin:0;padding:14px 18px;background:var(--code-bg);font-size:13px;line-height:1.7;overflow-x:auto}
      .detail pre .app{color:var(--text);font-weight:600}
      .detail h2+pre,.detail pre+h2{border-top:1px solid var(--line)}
      .detail pre+h2,.detail .tip+h2{margin-top:0}
      .detail .tip{margin:0;padding:12px 18px;border-bottom:1px solid var(--line);background:var(--accent-soft);font-size:14px}
      .detail .l{display:block}.detail .l b{color:var(--faint);font-weight:400}.detail .here{background:var(--accent-soft);color:var(--text);font-weight:600}
      .detail pre .fw{color:var(--faint)}
      .detail .hint{margin:0;padding:11px 18px;color:var(--faint);font-size:13px;border-top:1px solid var(--line)}
      .detail .msg+.hint{border-top:0;padding-top:0;padding-bottom:14px;border-bottom:1px solid var(--line)}
      .detail .hint code{font-size:.92em;padding:.1em .35em;border-radius:5px;background:var(--code-bg);color:var(--text)}
      .routes{width:100%;border-collapse:collapse;font-size:13px}
      .routes th{padding:8px 18px;text-align:left;font-weight:600;color:var(--faint);background:var(--code-bg);border-bottom:1px solid var(--line)}
      .routes td{padding:6px 18px;border-bottom:1px solid var(--line);font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;overflow-wrap:anywhere}
      .routes tr:last-child td{border-bottom:0}
      .routes td:first-child{color:var(--muted);font-weight:600;white-space:nowrap}
      .routes td:last-child{color:var(--muted)}
      .scroll{max-height:60vh;overflow:auto}
      @media (max-width:640px){.page{padding:18vh 16px 36px;align-items:flex-start}.page:has(.wide){padding-top:32px}
      .status{font-size:1.125rem}.status .code{padding-right:14px;margin-right:14px}
      .routes th,.routes td,.detail h2,.detail .msg,.detail pre,.detail .hint{padding-left:14px;padding-right:14px}
      .routes td:last-child,.routes th:last-child{display:none}}
    CSS
  end
end
