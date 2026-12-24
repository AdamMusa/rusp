module Words
  # Array#to_sentence
  def self.to_sentence(list, two: " and ")
    return "" if list.empty?
    return list[0].to_s if list.size == 1
    return list[0].to_s + two + list[1].to_s if list.size == 2
    list[0, list.size - 1].to_a.join(", ") + ", and " + list[list.size - 1].to_s
  end
end
