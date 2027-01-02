# rusp_mail's build-time half: the development mailbox's library and controller. The rusp command loads it
# (cli/rusp.rb); cli/modules.rb calls what it registers.
module RuspCLI
  ($rusp_cli_tools ||= [[""]].first(0)) << ["Rusp::Mailbox", "mailbox", "rusp_mail", ->(mode, dev, uses_db) { uses_db && mode == "app" && dev }, "mail_requires", "mailbox_module_code"]

  #: (String, Array[String]) -> void
  def self.mail_requires(m, tools)
    m << tool_gem_require("rusp_mail", "inbox") if tools.include?("mailbox")
    nil
  end

  # RuspMailboxController (app/controllers/rusp_mailbox_controller.rb replaces it).
  #: (String, Array[String], bool) -> String
  def self.mailbox_module_code(parent, info, admin)
    code = +""
    code << "class RuspMailboxController < #{parent}\n  include Rusp::MailInbox::Actions\n  protect_from_forgery\n  before_action :rusp_mailbox_guard\n  before_action :rusp_tool_guard\n\n"
    [%w[index index], %w[show show], %w[html html], %w[text text], %w[raw raw], %w[attachment attachment], %w[destroy destroy],
     %w[clear clear], %w[poll poll], %w[send_test test]].each do |pair|
      code << "  def #{pair[0]}\n    inbox_#{pair[1]}\n  end\n\n"
    end
    code << "  def inbox_snippet\n    #{mail_snippet.dump}\n  end\n\n"
    code << tool_guard_code("mailbox", "", "", info, admin) << "end\n\n"
    code
  end

  # The empty inbox's snippet: a delivery through one of the app's own
  # mailers, as the app would write it (`UserMailer.welcome(user).deliver_later`);
  # the app's mailers first, the generated authentication's last.
  #: () -> String
  def self.mail_snippet
    best = ""
    scan_classes("app/mailers").each do |c|
      cls = c[0].to_s
      next if cls.end_with?("Preview") || cls == "ApplicationMailer"
      m = c[2].find { |mm| mm[0].to_s != "initialize" && !mm[0].to_s.end_with?("?") && !mm[0].to_s.end_with?("!") }
      next if m.nil?
      args = m[1].to_s.split(",").map do |a|
        a = a.strip.sub(/\s*=.*\z/, "")
        (km = a.match(/\A(\w+):/)) ? "#{km[1]}: #{km[1]}" : a.delete_prefix("&").delete_prefix("**").delete_prefix("*")
      end.reject(&:empty?)
      line = "#{cls}.#{m[0]}#{args.empty? ? "" : "(" + args.join(", ") + ")"}.deliver_later"
      return line unless cls == "AuthenticationMailer"
      best = line if best.empty?
    end
    best.empty? ? "UserMailer.welcome(user).deliver_later   # after: rusp generate mailer User welcome" : best
  end
end
