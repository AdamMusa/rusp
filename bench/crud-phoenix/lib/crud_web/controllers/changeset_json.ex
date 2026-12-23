defmodule CrudWeb.ChangesetJSON do
  # {"errors":{"author":["must exist"],"title":["can't be blank"]}}, the
  # fields in the order their validations ran (as Rails reports them; the
  # key order of a map is not defined, so it is kept explicitly).
  def error(%{changeset: changeset}) do
    errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
    fields = changeset.errors |> Enum.reverse() |> Keyword.keys() |> Enum.uniq()
    %{errors: Jason.OrderedObject.new(for f <- fields, do: {f, errors[f]})}
  end
end
