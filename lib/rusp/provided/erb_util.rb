# ERB::Util.json_escape, which the framework the provided API stands for
# adds to erb (JSON made safe inside a <script>): Rusp.json_escape. Loaded
# only when a gem calls it (cli/gems.rb).
require "erb"

module ERB::Util
  def self.json_escape(s)
    Rusp.json_escape(s.to_s)
  end
end
