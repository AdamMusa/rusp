# rusp.js's live-view diff handling, without a browser: the merge of a
# server diff into the client's copy of a template and its render back to
# HTML (the same format test/views_feature_test.rb checks on the wire).
# Runs lib/rusp/assets/rusp.js under Node with a stand-in for the DOM.
# Skips when Node is not installed.
#
#   ruby test/live_client_feature_test.rb
require "minitest/autorun"
require "json"
require "open3"

ROOT = File.expand_path("..", __dir__)
NODE = `command -v node`.strip

class LiveClientTest < Minitest::Test
  STUB = <<~JS
    const noop = () => {};
    const el = { appendChild: noop, querySelectorAll: () => [], querySelector: () => null, addEventListener: noop, classList: { toggle: noop } };
    global.window = global;
    global.sessionStorage = { getItem: () => null, setItem: noop, removeItem: noop };
    global.document = { readyState: "loading", addEventListener: noop, createElement: () => el, head: el, body: el,
                        querySelector: () => null, querySelectorAll: () => [], documentElement: el };
    global.location = { href: "http://x/", protocol: "http:", host: "x" };
    global.history = { state: null, pushState: noop, replaceState: noop };
    global.addEventListener = noop;
    require(process.argv[1]);
    const R = global.Rusp;
  JS

  def run_js(code)
    skip "no node on this machine" if NODE.empty?
    out, st = Open3.capture2e(NODE, "-e", STUB + code, File.join(ROOT, "lib/rusp/assets/rusp.js"))
    assert st.success?, out
    JSON.parse(out)
  end

  def test_tree_diff_and_render
    r = run_js(<<~JS)
      const st = { 5: ["<p>", " / ", "</p>"], 6: ["<b>", "</b>"] };
      let t = R.merge(null, { s: 5, 0: "1", 1: { s: 6, 0: "x" } });
      const a = R.render(t, st);
      t = R.merge(t, { 0: "2" });
      const b = R.render(t, st);
      t = R.merge(t, { 1: { 0: "y" } });
      const c = R.render(t, st);
      t = R.merge(t, { 1: { s: 0 } });
      const d = R.render(t, Object.assign({ 0: [""] }, st));
      console.log(JSON.stringify([a, b, c, d]));
    JS
    assert_equal ["<p>1 / <b>x</b></p>", "<p>2 / <b>x</b></p>", "<p>2 / <b>y</b></p>", "<p>2 / </p>"], r
  end

  def test_loop_diff
    r = run_js(<<~JS)
      const st = { 7: ["<li>", "</li>"] };
      let l = R.merge(null, { s: 7, d: [["a"], ["b"], ["c"]] });
      const out = [R.render(l, st)];
      l = R.merge(l, { k: { 1: { 0: "B" } } });           // one item changed
      out.push(R.render(l, st));
      l = R.merge(l, { k: { 0: ["z"], 1: 0, 2: 1, 3: 2 }, n: 4 });  // inserted at the top
      out.push(R.render(l, st));
      l = R.merge(l, { k: {}, n: 2 });                      // cut to two
      out.push(R.render(l, st));
      console.log(JSON.stringify(out));
    JS
    assert_equal ["<li>a</li><li>b</li><li>c</li>", "<li>a</li><li>B</li><li>c</li>",
                  "<li>z</li><li>a</li><li>B</li><li>c</li>", "<li>z</li><li>a</li>"], r
  end

  def test_components_and_streams
    r = run_js(<<~JS)
      const st = { 3: ["<div>", "</div>"], 4: ["<i>", "</i>"], 8: ["<li id=\\"", "\\">", "</li>"] };
      const comps = { 2: { s: 4, 0: "c" } };
      const a = R.render({ s: 3, 0: "\\u00012" }, st, comps);
      const b = R.render({ s: 3, 0: { s: 8, d: [["r-1", "one"]], st: [[0], ["r-9"], 0, 0] } }, st);
      console.log(JSON.stringify([a, b]));
    JS
    assert_equal '<div><div rusp-component="2"><i>c</i></div></div>', r[0]
    assert_equal '<div><template rusp-stream="0"></template><li id="r-1">one</li></div>', r[1]
  end
end
