json.extract! note, :id, :title
json.words note.body.to_s.split.size
json.meta do
  json.created_at note.created_at.to_s
end
json.url note_url(note)
