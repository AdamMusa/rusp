# Runs in the job-runner process, not in a web worker.
class NoteCreatedJob < ApplicationJob
  retry_on attempts: 3

  def perform(args)
    note = Note.find(args["note_id"])
    note.update(body: note.body.to_s + " [processed by job]")
  end
end
