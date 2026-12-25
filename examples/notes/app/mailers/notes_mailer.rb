# `default from:` comes from ApplicationMailer
class NotesMailer < ApplicationMailer
  def created(note)
    mail to: "owner@example.com", subject: "New note: #{note.title}", body: "A note was created:\n\n#{note.body}"
  end
end
