defmodule PageWeb.RoomJSON do
  # Jason.OrderedObject keeps the keys in SPEC.md's order (a map's keys
  # would come out sorted).
  def messages(%{messages: messages}) do
    for m <- messages do
      Jason.OrderedObject.new(
        id: m.id,
        body: m.body,
        created_at: NaiveDateTime.to_string(m.created_at),
        user: Jason.OrderedObject.new(id: m.user.id, name: m.user.name)
      )
    end
  end
end
