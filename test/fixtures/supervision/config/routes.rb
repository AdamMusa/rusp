Rusp.routes do
  get "/pid", to: "pages#pid"
  get "/items", to: "pages#items"
  get "/crash", to: "pages#crash"
  get "/crash_loop", to: "pages#crash_loop"
  get "/stall", to: "pages#stall"
  get "/hash", to: "pages#pwhash"
  get "/boom", to: "pages#boom"
  get "/hog", to: "pages#hog"
  get "/rooms/start", to: "pages#room_start"
  get "/rooms/stop", to: "pages#room_stop"
  get "/rooms/list", to: "pages#room_list"
  get "/rooms/has", to: "pages#room_has"
end
