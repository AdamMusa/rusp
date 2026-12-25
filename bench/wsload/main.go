// wsload: WebSocket load generator speaking the actioncable-v1-json subprotocol.
// Every WebSocket server in bench/ is measured with it.
//
//	wsload -mode echo   -c 64 -d 5s     request/response round trips
//	wsload -mode fanout -subs 1000 -d 5s one publisher, N subscribers
//	wsload -mode hold   -n 10000        open N subscribed sockets, hold them
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

var (
	addr  = flag.String("addr", "127.0.0.1:7300", "host:port")
	path  = flag.String("path", "/cable", "endpoint")
	mode  = flag.String("mode", "echo", "echo | fanout | hold")
	conns = flag.Int("c", 64, "echo: connections")
	subs  = flag.Int("subs", 1000, "fanout: subscribers")
	win   = flag.Int("w", 8, "fanout: messages in flight")
	dur   = flag.Duration("d", 5*time.Second, "duration")
	warm  = flag.Duration("warm", time.Second, "warm-up")
	n     = flag.Int("n", 10000, "hold: connections")
	size  = flag.Int("size", 64, "message body bytes")
)

const ident = `{"channel":"BenchChannel"}`

type envelope struct {
	Type       string          `json:"type"`
	Identifier string          `json:"identifier"`
	Message    json.RawMessage `json:"message"`
}

func dial() *websocket.Conn {
	u := url.URL{Scheme: "ws", Host: *addr, Path: *path}
	d := websocket.Dialer{HandshakeTimeout: 10 * time.Second, Subprotocols: []string{"actioncable-v1-json"}}
	for tries := 0; ; tries++ {
		c, _, err := d.Dial(u.String(), nil)
		if err == nil {
			return c
		}
		if tries > 50 {
			fmt.Fprintln(os.Stderr, "dial:", err)
			os.Exit(1)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// Connects, waits for welcome, subscribes, waits for confirmation.
func subscribed() *websocket.Conn {
	c := dial()
	for {
		var e envelope
		if err := c.ReadJSON(&e); err != nil {
			fmt.Fprintln(os.Stderr, "welcome:", err)
			os.Exit(1)
		}
		if e.Type == "welcome" {
			break
		}
	}
	sub, _ := json.Marshal(map[string]string{"command": "subscribe", "identifier": ident})
	c.WriteMessage(websocket.TextMessage, sub)
	for {
		var e envelope
		if err := c.ReadJSON(&e); err != nil {
			fmt.Fprintln(os.Stderr, "subscribe:", err)
			os.Exit(1)
		}
		if e.Type == "confirm_subscription" {
			return c
		}
		if e.Type == "reject_subscription" {
			fmt.Fprintln(os.Stderr, "subscription rejected")
			os.Exit(1)
		}
	}
}

func action(name string, id int64, body string) []byte {
	data, _ := json.Marshal(map[string]any{"action": name, "id": id, "t": time.Now().UnixNano(), "body": body})
	m, _ := json.Marshal(map[string]string{"command": "message", "identifier": ident, "data": string(data)})
	return m
}

type payload struct {
	ID int64 `json:"id"`
	T  int64 `json:"t"`
}

// Next non-ping message's payload.
func next(c *websocket.Conn) (payload, error) {
	for {
		_, raw, err := c.ReadMessage()
		if err != nil {
			return payload{}, err
		}
		var e envelope
		if json.Unmarshal(raw, &e) != nil || e.Type == "ping" || len(e.Message) == 0 {
			continue
		}
		var p payload
		json.Unmarshal(e.Message, &p)
		return p, nil
	}
}

// Opens and subscribes every connection, at most 64 handshakes at a time
// (macOS caps a listen backlog at 128).
func dialAll(cs []*websocket.Conn) {
	var wg sync.WaitGroup
	sem := make(chan struct{}, 64)
	for i := range cs {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int) { defer wg.Done(); cs[i] = subscribed(); <-sem }(i)
	}
	wg.Wait()
}

func pct(l []time.Duration, p float64) time.Duration {
	if len(l) == 0 {
		return 0
	}
	return l[int(float64(len(l)-1)*p)]
}

func report(kind string, count int64, el time.Duration, lats []time.Duration) {
	sort.Slice(lats, func(a, b int) bool { return lats[a] < lats[b] })
	fmt.Printf("mode=%s msgs=%d rate=%.0f p50=%v p99=%v max=%v\n", kind, count, float64(count)/el.Seconds(),
		pct(lats, .5), pct(lats, .99), pct(lats, 1))
}

func echo() {
	body := strings.Repeat("x", *size)
	var counting atomic.Bool
	var total atomic.Int64
	var mu sync.Mutex
	var lats []time.Duration
	stop := make(chan struct{})
	var wg sync.WaitGroup
	cs := make([]*websocket.Conn, *conns)
	dialAll(cs)
	lcap := 1 << 15
	if *conns > 64 {
		lcap = (1 << 21) / *conns
	}
	for _, c := range cs {
		wg.Add(1)
		go func(c *websocket.Conn) {
			defer wg.Done()
			local := make([]time.Duration, 0, lcap)
			defer func() { mu.Lock(); lats = append(lats, local...); mu.Unlock() }()
			var id int64
			for {
				select {
				case <-stop:
					return
				default:
				}
				id++
				t0 := time.Now()
				c.SetReadDeadline(t0.Add(5 * time.Second))
				if c.WriteMessage(websocket.TextMessage, action("echo", id, body)) != nil {
					return
				}
				if _, err := next(c); err != nil {
					return
				}
				if counting.Load() {
					total.Add(1)
					if len(local) < cap(local) {
						local = append(local, time.Since(t0))
					}
				}
			}
		}(c)
	}
	time.Sleep(*warm)
	counting.Store(true)
	start := time.Now()
	time.Sleep(*dur)
	counting.Store(false)
	el := time.Since(start)
	close(stop)
	for _, c := range cs {
		c.Close()
	}
	wg.Wait()
	report("echo", total.Load(), el, lats)
}

// One publisher sends "broadcast" actions; every subscriber must receive
// every message. At most -w messages are in flight (sent but not yet
// received by all subscribers). Rate = deliveries per second.
func fanout() {
	body := strings.Repeat("x", *size)
	s := *subs
	cs := make([]*websocket.Conn, s)
	dialAll(cs)
	lcap := 4096
	if s > 1000 {
		lcap = (1 << 22) / s
	}
	pub := subscribed()
	const ring = 1 << 16
	var got [ring]atomic.Int64
	done := make(chan int64, ring)
	var counting atomic.Bool
	var deliveries atomic.Int64
	var mu sync.Mutex
	var lats []time.Duration
	var wg sync.WaitGroup
	for _, c := range cs {
		wg.Add(1)
		go func(c *websocket.Conn) {
			defer wg.Done()
			local := make([]time.Duration, 0, lcap)
			defer func() { mu.Lock(); lats = append(lats, local...); mu.Unlock() }()
			for {
				p, err := next(c)
				if err != nil {
					return
				}
				if counting.Load() {
					deliveries.Add(1)
					if len(local) < cap(local) && p.ID%7 == 0 {
						local = append(local, time.Duration(time.Now().UnixNano()-p.T))
					}
				}
				if got[p.ID%ring].Add(1) == int64(s) {
					got[p.ID%ring].Store(0)
					done <- p.ID
				}
			}
		}(c)
	}
	go func() { for { if _, err := next(pub); err != nil { return } } }() // the publisher is subscribed too: drain
	var sent int64
	inflight := 0
	start := time.Now()
	var measured time.Time
	deadline := start.Add(*warm + *dur)
	for time.Now().Before(deadline) {
		for inflight < *win {
			sent++
			pub.WriteMessage(websocket.TextMessage, action("broadcast", sent, body))
			inflight++
		}
		select {
		case <-done:
			inflight--
		case <-time.After(5 * time.Second):
			fmt.Fprintln(os.Stderr, "fanout: a message was not delivered to every subscriber within 5s")
			os.Exit(1)
		}
		if !counting.Load() && time.Since(start) > *warm {
			counting.Store(true)
			measured = time.Now()
		}
	}
	el := time.Since(measured)
	counting.Store(false)
	for _, c := range cs {
		c.Close()
	}
	pub.Close()
	wg.Wait() // readers hand their latency samples back as they exit
	report("fanout(subs="+strconv.Itoa(s)+")", deliveries.Load(), el, lats)
}

func hold() {
	cs := make([]*websocket.Conn, *n)
	var wg sync.WaitGroup
	sem := make(chan struct{}, 128)
	for i := range cs {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int) { defer wg.Done(); cs[i] = subscribed(); <-sem }(i)
	}
	wg.Wait()
	fmt.Printf("holding %d subscribed connections\n", *n)
	os.Stdout.Sync()
	// Drain pings so the server never sees a stalled reader.
	for _, c := range cs {
		go func(c *websocket.Conn) { for { if _, _, err := c.ReadMessage(); err != nil { return } } }(c)
	}
	time.Sleep(*dur)
	for _, c := range cs {
		c.Close()
	}
}

func main() {
	flag.Parse()
	switch *mode {
	case "echo":
		echo()
	case "fanout":
		fanout()
	case "hold":
		hold()
	default:
		fmt.Fprintln(os.Stderr, "unknown mode")
		os.Exit(2)
	}
}
