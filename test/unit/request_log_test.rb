# The request log's formatting (lib/rusp/support/request_log.rb): times in
# milliseconds with one decimal, parameters nested back from form names and filtered,
# statement names and bound values, template file names.
class RequestLogTest < Rusp::TestCase
  def test_times
    assert_equal "0.0", Rusp::RequestLog.ms1(0)
    assert_equal "0.4", Rusp::RequestLog.ms1(449)
    assert_equal "0.5", Rusp::RequestLog.ms1(450)
    assert_equal "12.3", Rusp::RequestLog.ms1(12_340)
    assert_equal "0.0", Rusp::RequestLog.ms1(-5)
    assert_equal "3.21", Rusp::RequestLog.ms2(3_210)
    assert_equal "3.05", Rusp::RequestLog.ms2(3_050)
    assert_equal "(Duration: 1.9ms | GC: 0.0ms)", Rusp::RequestLog.dur(1_900, 0)
  end

  def test_parameters_nested_and_filtered
    Rusp::RequestLog::FILTERS.clear
    %w[passw token].each { |f| Rusp::RequestLog::FILTERS << f }
    t = Rusp::Params.table
    t["post[title]"] = "Hi"
    t["post[password]"] = "hunter2"
    t["authenticity_token"] = "abc"
    t["tags[]"] = "a"
    t["id"] = "5"
    assert_equal "{\"post\" => {\"title\" => \"Hi\", \"password\" => \"[FILTERED]\"}, \"authenticity_token\" => \"[FILTERED]\", " \
                 "\"tags\" => [\"a\"], \"id\" => \"5\"}", Rusp::RequestLog.params_text(t)
    Rusp::RequestLog.filters_boot
  end

  def test_filtered_names
    Rusp::RequestLog.filters_boot
    assert Rusp::RequestLog.filtered?("password_digest")
    assert Rusp::RequestLog.filtered?("API_KEY")
    assert Rusp::RequestLog.filtered?("email")
    refute Rusp::RequestLog.filtered?("title")
    refute Rusp::RequestLog.filtered?("")
  end

  def test_statement_names
    rl = Rusp::RequestLog
    assert_equal "Post Load", rl.sql_name("SELECT \"posts\".* FROM \"posts\" WHERE \"posts\".\"id\" = ? LIMIT ?", "")
    assert_equal "Comment Load", rl.sql_name("SELECT * FROM posts", "Comment")
    assert_equal "Post Count", rl.sql_name("SELECT COUNT(*) FROM \"posts\"", "")
    assert_equal "Post Exists?", rl.sql_name("SELECT 1 AS one FROM \"posts\" LIMIT ?", "")
    assert_equal "BlogPost Create", rl.sql_name("INSERT INTO \"blog_posts\" (\"title\") VALUES (?)", "")
    assert_equal "Category Update", rl.sql_name("UPDATE categories SET name = ? WHERE id = ?", "")
    assert_equal "Post Destroy", rl.sql_name("DELETE FROM \"posts\" WHERE \"posts\".\"id\" = ?", "")
    assert_equal "TRANSACTION", rl.sql_name("BEGIN", "")
    assert_equal "TRANSACTION", rl.sql_name("COMMIT", "")
    assert_equal "SQL", rl.sql_name("PRAGMA table_info(posts)", "")
    assert_equal "SQL", rl.sql_name("SELECT 1", "")
  end

  def test_bound_values
    rl = Rusp::RequestLog
    rl.filters_boot
    assert_equal "[[\"id\", 1], [\"LIMIT\", 1]]", rl.binds_text("SELECT \"posts\".* FROM \"posts\" WHERE \"posts\".\"id\" = ? LIMIT ?", [1, 1])
    assert_equal "[[\"title\", \"Hi\"], [\"password_digest\", \"[FILTERED]\"]]",
                 rl.binds_text("INSERT INTO \"posts\" (\"title\", \"password_digest\") VALUES (?, ?)", ["Hi", "x"])
    assert_equal "[[\"name\", nil], [\"id\", 3]]", rl.binds_text("UPDATE users SET name = $1 WHERE id = $2", [nil, 3])
    assert_equal "", rl.binds_text("SELECT 1", [])
  end

  def test_sql_colors
    rl = Rusp::RequestLog
    assert_equal rl::BLUE, rl.sql_color("SELECT 1")
    assert_equal rl::GREEN, rl.sql_color("INSERT INTO x VALUES (1)")
    assert_equal rl::YELLOW, rl.sql_color("UPDATE x SET a = 1")
    assert_equal rl::RED, rl.sql_color("DELETE FROM x")
    assert_equal rl::CYAN, rl.sql_color("BEGIN")
    assert_equal rl::MAGENTA, rl.sql_color("PRAGMA foreign_keys")
  end

  def test_template_files
    rl = Rusp::RequestLog
    assert_equal "posts/index.html.erb", rl.template_file("posts/index", false)
    assert_equal "posts/_post.html.erb", rl.template_file("posts/post", true)
    assert_equal "admin/users/_row.text.erb", rl.template_file("admin/users/row.text", true)
    assert_equal "_card.html.erb", rl.template_file("card", true)
  end
end
