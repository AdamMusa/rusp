# ./bin/library db:seed -- safe to run any number of times.
Facet.seed do
  le_guin = Author.find_or_create_by(name: "Ursula K. Le Guin") { |a| a.biography = "Earthsea, Hainish cycle." }
  herbert = Author.find_or_create_by(name: "Frank Herbert")
  classic = Tag.find_or_create_by(name: "classic")
  scifi = Tag.find_or_create_by(name: "science fiction")
  fiction = Category.find_or_create_by(name: "Fiction")
  [["The Left Hand of Darkness", le_guin, 304], ["The Dispossessed", le_guin, 387], ["Dune", herbert, 412]].each do |row|
    author = row[1]
    book = Book.find_or_create_by(title: row[0].to_s, author_id: author.id) do |b|
      b.pages = row[2]
      b.status = "published"
    end
    book.tags << scifi unless book.tags.exists?(scifi.id)
    book.tags << classic unless book.tags.exists?(classic.id)
    book.categories << fiction unless book.categories.exists?(fiction.id)
  end
end
