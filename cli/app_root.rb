# Where the app is. A command that works on an app (server, console,
# routes, test, generate, db:*, check, lint, build...) run from a folder
# inside it, app/controllers or test/models, works on the whole app: the
# command moves up to the folder holding config/routes.rb (or a one-file
# app.rb) and runs there. Arguments naming a path
# from the folder it was run in are rewritten from the app's folder
# (`rusp test models/user_test.rb` in test/ is test/models/user_test.rb).
#
# The gem's launcher (exe/rusp, which reads the app's rusp.lock to pick its
# Rusp and Spinel) and the command itself (cli/rusp.rb, which a clone's
# bin/rusp runs directly) both start with RuspAppRoot.enter; the second
# call finds itself in the app already. Plain Ruby, no other file needed.
module RuspAppRoot
  # Commands that work in the folder they are run in: they make an app or
  # convert the one a path names.
  STAY = %w[new convert migrate-from-rails].freeze

  # Is dir an app's folder: config/routes.rb, or a one-file app (an app.rb
  # that loads Rusp)?
  #: (String) -> bool
  def self.app?(dir)
    return true if File.file?(File.join(dir, "config/routes.rb"))
    one = File.join(dir, "app.rb")
    File.file?(one) && File.read(one).match?(/\bRusp\.run\b|require(_relative)?\s*\(?\s*["'][^"']*\brusp["']/)
  rescue SystemCallError
    false
  end

  # The app's folder: dir or the nearest folder above it that is one; nil
  # outside any.
  #: (String) -> String?
  def self.find(dir)
    d = File.expand_path(dir)
    loop do
      return d if app?(d)
      up = File.dirname(d)
      return nil if up == d
      d = up
    end
  end

  # Moves to the app's folder when the command is run from a folder inside
  # it, and answers argv with its paths rewritten (argv as it is when
  # nothing moves: in the app's folder, outside any app, or a STAY command).
  #: (Array[String]) -> Array[String]
  def self.enter(argv)
    cmd = argv[0].to_s
    return argv if cmd.empty? || STAY.include?(cmd)
    here = Dir.pwd
    return argv if app?(here)
    root = find(File.dirname(here))
    return argv if root.nil?
    Dir.chdir(root)
    [argv[0]] + argv.drop(1).map { |a| relocate(a.to_s, here, root) }
  end

  # An argument that names a path from `here` (a file or folder there,
  # with an optional :LINE; or one written ./x or ../x), as a path from
  # root; any other argument as it is.
  #: (String, String, String) -> String
  def self.relocate(arg, here, root)
    return arg if arg.empty? || arg.start_with?("-") || arg.start_with?("/")
    path, line = arg.match(/\A(.+?)(:\d+)?\z/).captures
    named = arg.start_with?("./", "../") || ((path.include?("/") || path.include?(".")) && File.exist?(File.join(here, path)))
    return arg unless named
    full = File.expand_path(path, here)
    rel = full == root ? "." : full.delete_prefix(root + "/")
    (rel == full ? full : rel) + line.to_s
  end

  # The error of an app command run outside any app.
  #: (String) -> String
  def self.missing(dir)
    "not in a Rusp app: no config/routes.rb (or one-file app.rb) in #{dir} or any folder above it\n" \
      "`rusp new NAME` creates an app; run this command inside one"
  end
end
