// Go: gorilla/websocket with the usual hub pattern (one writer goroutine
// and buffered channel per client, broadcast marshals once).
package main

import (
	"encoding/json"
	"net/http"
	"sync"

	"github.com/gorilla/websocket"
)

type client struct{ send chan []byte }

var (
	mu       sync.RWMutex
	clients  = map[*client]bool{}
	upgrader = websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }, Subprotocols: []string{"actioncable-v1-json"}}
)

type in struct {
	Command    string `json:"command"`
	Identifier string `json:"identifier"`
	Data       string `json:"data"`
}

func handle(w http.ResponseWriter, r *http.Request) {
	c, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	cl := &client{send: make(chan []byte, 1024)}
	go func() {
		for m := range cl.send {
			if c.WriteMessage(websocket.TextMessage, m) != nil {
				break
			}
		}
		c.Close()
	}()
	cl.send <- []byte(`{"type":"welcome"}`)
	defer func() {
		mu.Lock()
		delete(clients, cl)
		mu.Unlock()
		close(cl.send)
	}()
	for {
		_, raw, err := c.ReadMessage()
		if err != nil {
			return
		}
		var m in
		if json.Unmarshal(raw, &m) != nil {
			continue
		}
		switch m.Command {
		case "subscribe":
			mu.Lock()
			clients[cl] = true
			mu.Unlock()
			b, _ := json.Marshal(map[string]string{"identifier": m.Identifier, "type": "confirm_subscription"})
			cl.send <- b
		case "message":
			var data map[string]any
			if json.Unmarshal([]byte(m.Data), &data) != nil {
				continue
			}
			out, _ := json.Marshal(map[string]any{"identifier": m.Identifier, "message": data})
			if data["action"] == "echo" {
				cl.send <- out
			} else if data["action"] == "broadcast" {
				mu.RLock()
				for o := range clients {
					o.send <- out
				}
				mu.RUnlock()
			}
		}
	}
}

func main() {
	http.HandleFunc("/cable", handle)
	http.ListenAndServe("127.0.0.1:7311", nil)
}
