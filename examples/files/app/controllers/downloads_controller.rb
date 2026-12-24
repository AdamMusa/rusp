class DownloadsController < ApplicationController
  # Bytes made on the fly: Content-Disposition, ETag, Range all handled.
  def report
    csv = +"id,name\n"
    (1..100).each { |i| csv << "#{i},user #{i}\n" }
    send_data csv, filename: "report #{Time.now.year}.csv", type: "text/csv"
  end

  # A file on disk: only the requested range is read.
  def file
    Facet::Storage.put("downloads/numbers.txt", (0...1000).map { |i| format("%04d\n", i) }.join) unless Facet::Storage.exists?("downloads/numbers.txt")
    send_file Facet::Storage.path("downloads/numbers.txt"), disposition: params[:inline] ? "inline" : "attachment"
  end

  # A file larger than Facet::FileStream::INLINE: sent from disk as the
  # socket drains, not read into memory.
  def big
    unless Facet::Storage.exists?("downloads/big.bin")
      Facet::Storage.put("downloads/big.bin", (0...300_000).map { |i| format("%09d\n", i) }.join)
    end
    send_file Facet::Storage.path("downloads/big.bin")
  end
end
