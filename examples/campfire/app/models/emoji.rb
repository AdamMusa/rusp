module Emoji
  REACTIONS = [["👍", "Thumbs up"], ["👏", "Clapping"], ["👋", "Waving hand"], ["💪", "Muscle"],
               ["❤️", "Red heart"], ["😂", "Face with tears of joy"], ["🎉", "Party popper"], ["🔥", "Fire"]]

  # String#all_emoji? (lib/rails_ext/string.rb): only emoji, joiners,
  # variation selectors and spaces.
  def self.all_emoji?(s)
    t = s.strip
    return false if t.empty?
    t.each_char do |c|
      o = c.ord
      next if o == 32 || o == 0x200D || (o >= 0xFE00 && o <= 0xFE0F) || o == 0x20E3
      next if o >= 0x1F000 && o <= 0x1FAFF
      next if o >= 0x2190 && o <= 0x2BFF
      next if o >= 0x2300 && o <= 0x23FF
      next if o >= 0xE0020 && o <= 0xE007F
      next if o >= 0x1F1E6 && o <= 0x1F1FF
      next if o == 0x00A9 || o == 0x00AE || o == 0x203C || o == 0x2049 || o == 0x2122 || o == 0x2139 || o == 0x3030 || o == 0x303D
      return false
    end
    true
  end
end
