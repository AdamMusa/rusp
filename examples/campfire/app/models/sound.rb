# Campfire's /play sounds (app/models/sound.rb).
class Sound
  attr_reader :name, :text, :image, :width, :height

  def initialize(name, text, image, width, height)
    @name = name
    @text = text
    @image = image
    @width = width
    @height = height
  end

  def asset_path
    name + ".mp3"
  end

  def image?
    !image.empty?
  end

  def self.find_by_name(n)
    case n
    when "56k" then Sound.new("56k", "", "sounds/56k.webp", 79, 33)
    when "bell" then Sound.new("bell", "🔔", "", 0, 0)
    when "bezos" then Sound.new("bezos", "😆💭", "", 0, 0)
    when "bueller" then Sound.new("bueller", "anyone?", "", 0, 0)
    when "butts" then Sound.new("butts", "👐 🚬", "", 0, 0)
    when "clowntown" then Sound.new("clowntown", "", "sounds/clowntown.webp", 210, 150)
    when "cottoneyejoe" then Sound.new("cottoneyejoe", "🎶🙉🎶 ", "", 0, 0)
    when "crickets" then Sound.new("crickets", "hears crickets chirping", "", 0, 0)
    when "curb" then Sound.new("curb", "", "sounds/curb.webp", 150, 101)
    when "dadgummit" then Sound.new("dadgummit", "dad gummit!! 🎣", "", 0, 0)
    when "dangerzone" then Sound.new("dangerzone", "", "sounds/dangerzone.webp", 157, 32)
    when "danielsan" then Sound.new("danielsan", "🎆 🏆 🎆", "", 0, 0)
    when "deeper" then Sound.new("deeper", "", "sounds/top.webp", 188, 80)
    when "ballmer" then Sound.new("ballmer", "developers!", "", 0, 0)
    when "donotwant" then Sound.new("donotwant", "", "sounds/donotwant.webp", 150, 150)
    when "drama" then Sound.new("drama", "", "sounds/drama.webp", 300, 16)
    when "flawless" then Sound.new("flawless", "#flawless", "", 0, 0)
    when "glados" then Sound.new("glados", "🤖💢", "", 0, 0)
    when "gogogo" then Sound.new("gogogo", "Go, go, go!", "", 0, 0)
    when "greatjob" then Sound.new("greatjob", "", "sounds/greatjob.webp", 79, 16)
    when "greyjoy" then Sound.new("greyjoy", "😖🎺", "", 0, 0)
    when "guarantee" then Sound.new("guarantee", "guarantees it 👌", "", 0, 0)
    when "heygirl" then Sound.new("heygirl", "✨💁✨", "", 0, 0)
    when "honk" then Sound.new("honk", "HONK", "", 0, 0)
    when "horn" then Sound.new("horn", "🐶 ✂️ 🐱", "", 0, 0)
    when "horror" then Sound.new("horror", "💀 💀 💀 💀 💀 💀 💀", "", 0, 0)
    when "inconceivable" then Sound.new("inconceivable", "doesn't think it means what you think it means…", "", 0, 0)
    when "letitgo" then Sound.new("letitgo", "❄️👩❄️⛄️❄️", "", 0, 0)
    when "live" then Sound.new("live", "is DOING IT LIVE", "", 0, 0)
    when "loggins" then Sound.new("loggins", "", "sounds/loggins.webp", 200, 151)
    when "makeitso" then Sound.new("makeitso", "make it so 👉", "", 0, 0)
    when "noooo" then Sound.new("noooo", "👸💀😒", "", 0, 0)
    when "nyan" then Sound.new("nyan", "", "sounds/nyan.webp", 36, 15)
    when "ohmy" then Sound.new("ohmy", "raises an eyebrow 😏", "", 0, 0)
    when "ohyeah" then Sound.new("ohyeah", "isn't playing by the rules", "", 0, 0)
    when "pushit" then Sound.new("pushit", "", "sounds/pushit.webp", 104, 15)
    when "rimshot" then Sound.new("rimshot", "plays a rimshot", "", 0, 0)
    when "rollout" then Sound.new("rollout", "is rolling out 🚗", "", 0, 0)
    when "rumble" then Sound.new("rumble", "", "sounds/rumble.webp", 220, 150)
    when "sax" then Sound.new("sax", "🌇🎷🎶", "", 0, 0)
    when "secret" then Sound.new("secret", "found a secret area 🔑", "", 0, 0)
    when "sexyback" then Sound.new("sexyback", "🔞", "", 0, 0)
    when "story" then Sound.new("story", "and now you know…", "", 0, 0)
    when "tada" then Sound.new("tada", "plays a fanfare 🎏", "", 0, 0)
    when "tmyk" then Sound.new("tmyk", "✨ ⭐️ The More You Know ✨ ⭐️", "", 0, 0)
    when "totes" then Sound.new("totes", "😁👍", "", 0, 0)
    when "trololo" then Sound.new("trololo", "трололо", "", 0, 0)
    when "trombone" then Sound.new("trombone", "plays a sad trombone", "", 0, 0)
    when "unix" then Sound.new("unix", "knows this 💻", "", 0, 0)
    when "vuvuzela" then Sound.new("vuvuzela", "======<() ~ ♪ ~♫", "", 0, 0)
    when "what" then Sound.new("what", "", "sounds/what.webp", 100, 131)
    when "whoomp" then Sound.new("whoomp", "👏‼️😎", "", 0, 0)
    when "wups" then Sound.new("wups", "wups!", "", 0, 0)
    when "yay" then Sound.new("yay", "", "sounds/yay.webp", 103, 50)
    when "yeah" then Sound.new("yeah", "", "sounds/yeah.webp", 104, 15)
    when "yodel" then Sound.new("yodel", "📣🗻🙉", "", 0, 0)
    end
  end
end
