# Code that waits for the app to load, and lib extensions found by listing.
Rails.application.config.after_initialize do
  $pages_booted = true
end

Rails.application.config.to_prepare do
  $pages_prepared = Note.name
end

ActiveSupport.on_load(:active_record) do
  $pages_records = true
end

%w[ ext ].each do |dir|
  Dir["#{Rails.root}/lib/#{dir}/*"].each { |path| require "#{dir}/#{File.basename(path)}" }
end
