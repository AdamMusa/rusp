# Inbound mail to support@...: records what it read.
class SupportMailbox < Facet::Mailbox
  def process
    if mail.text_body.strip.empty?
      bounce_with "empty message"
      return
    end
    names = mail.attachments.map { |a| "#{a.filename}(#{a.content_type},#{a.body.bytesize})" }.join("+")
    ScheduleRun.create(name: "mail:#{inbound_email_id}:#{mail.subject}|#{mail.from.first}|#{mail.text_body.strip}|#{names}")
  end
end

# Anything else.
class CatchAllMailbox < Facet::Mailbox
  def process
    raise "catch-all refuses #{mail.subject}" if mail.subject.include?("explode")
    ScheduleRun.create(name: "mail:#{inbound_email_id}:catch-all:#{mail.to.first}")
  end
end
