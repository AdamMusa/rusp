namespace :notes do
  desc "Counts the notes"
  task count: :environment do
    puts "notes: #{Note.count}"
  end
end
