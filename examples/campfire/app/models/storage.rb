# Where Campfire keeps its files: CAMPFIRE_STORAGE_PATH (default "storage"),
# with the database in db/ and Active Storage's Disk service in files/, as
# the Rails app and the ports lay them out.
module Storage
  def self.root
    r = ENV["CAMPFIRE_STORAGE_PATH"].to_s
    r.empty? ? "storage" : r
  end

  def self.database_path
    d = ENV["CAMPFIRE_DATABASE_PATH"].to_s
    d.empty? ? Storage.root + "/db/production.sqlite3" : d
  end

  def self.files_root
    f = ENV["CAMPFIRE_FILES_PATH"].to_s
    f.empty? ? Storage.root + "/files" : f
  end

  def self.mkdir_p(dir)
    parts = dir.split("/")
    path = dir.start_with?("/") ? "" : "."
    parts.each do |p|
      next if p.empty?
      path = path + "/" + p
      Dir.mkdir(path) unless Dir.exist?(path)
    end
  end
end
