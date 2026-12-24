// Go: gorilla/websocket with the usual hub pattern (one writer goroutine
// and buffered channel per client, broadcast marshals once).
package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"sync"

	"github.com/gorilla/websocket"
)

type client struct {
	send  chan []byte
	topic string
}

// Subscribers per topic: the subscription identifier (bench/scale_run.rb
// gives each room its own; bench/ws_run.rb uses one).
var (
	mu       sync.RWMutex
	topics   = map[string]map[*client]bool{}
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
		if t := topics[cl.topic]; t != nil {
			delete(t, cl)
			if len(t) == 0 {
				delete(topics, cl.topic)
			}
		}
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
			if cl.topic == "" {
				cl.topic = m.Identifier
				t := topics[cl.topic]
				if t == nil {
					t = map[*client]bool{}
					topics[cl.topic] = t
				}
				t[cl] = true
			}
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
				for o := range topics[m.Identifier] {
					o.send <- out
				}
				mu.RUnlock()
			}
		}
	}
}

func main() {
	http.HandleFunc("/cable", handle)
	// PORTS=a-b (bench/scale_run.rb) listens on every port of the range.
	lo, hi := 7311, 7311
	if p := os.Getenv("PORTS"); p != "" {
		if n, _ := fmt.Sscanf(p, "%d-%d", &lo, &hi); n < 2 {
			hi = lo
		}
	}
	for p := lo + 1; p <= hi; p++ {
		go http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", p), nil)
	}
	http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", lo), nil)
}
