// loadgen: a small wrk-style HTTP/1.1 keep-alive load generator.
// Every server in the comparison is measured with this same tool.
package main

import (
	"bufio"
	"bytes"
	"flag"
	"fmt"
	"net"
	"os"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:3000", "host:port")
	path := flag.String("path", "/", "request path")
	conns := flag.Int("c", 64, "concurrent connections")
	dur := flag.Duration("d", 10*time.Second, "duration")
	pipe := flag.Int("p", 1, "pipeline depth (requests in flight per connection)")
	warm := flag.Duration("w", 1*time.Second, "warm-up (not counted)")
	flag.Parse()

	req := []byte("GET " + *path + " HTTP/1.1\r\nHost: localhost\r\nUser-Agent: loadgen\r\nAccept: */*\r\n\r\n")
	batch := bytes.Repeat(req, *pipe)

	var counting atomic.Bool
	var total, errs atomic.Int64
	var mu sync.Mutex
	var lats []time.Duration
	stop := make(chan struct{})
	var wg sync.WaitGroup

	// Every connection is opened before any request is sent (at most 128
	// dials in flight: macOS caps a listen backlog at kern.ipc.somaxconn,
	// 128), so thousands of connections are all established when the
	// warm-up starts instead of retrying their SYNs through the measurement.
	first := make([]net.Conn, *conns)
	{
		var dwg sync.WaitGroup
		sem := make(chan struct{}, 128)
		for i := range first {
			dwg.Add(1)
			sem <- struct{}{}
			go func(i int) {
				defer dwg.Done()
				defer func() { <-sem }()
				for tries := 0; tries < 100; tries++ {
					c, err := net.Dial("tcp", *addr)
					if err == nil {
						first[i] = c
						return
					}
					time.Sleep(20 * time.Millisecond)
				}
			}(i)
		}
		dwg.Wait()
	}
	// Latency samples kept per connection: 16k, fewer with many connections.
	lcap := 1 << 14
	if *conns > 64 {
		lcap = (1 << 20) / *conns
	}
	rsize := 64 << 10
	if *conns > 256 {
		rsize = 8 << 10 // thousands of connections: keep the client's memory in check
	}

	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(c0 net.Conn) {
			defer wg.Done()
			local := make([]time.Duration, 0, lcap)
			defer func() { mu.Lock(); lats = append(lats, local...); mu.Unlock() }()
			for {
				select {
				case <-stop:
					if c0 != nil {
						c0.Close()
					}
					return
				default:
				}
				c := c0
				c0 = nil
				if c == nil {
					var err error
					c, err = net.Dial("tcp", *addr)
					if err != nil {
						errs.Add(1)
						time.Sleep(10 * time.Millisecond)
						continue
					}
				}
				r := bufio.NewReaderSize(c, rsize)
				for {
					select {
					case <-stop:
						c.Close()
						return
					default:
					}
					t0 := time.Now()
					c.SetDeadline(t0.Add(5 * time.Second))
					if _, err := c.Write(batch); err != nil {
						errs.Add(1)
						break
					}
					ok := true
					for k := 0; k < *pipe; k++ {
						if err := readResp(r); err != nil {
							errs.Add(1)
							ok = false
							break
						}
					}
					if !ok {
						break
					}
					if counting.Load() {
						total.Add(int64(*pipe))
						if len(local) < cap(local) {
							local = append(local, time.Since(t0))
						}
					}
				}
				c.Close()
			}
		}(first[i])
	}
	time.Sleep(*warm)
	counting.Store(true)
	start := time.Now()
	time.Sleep(*dur)
	counting.Store(false)
	el := time.Since(start)
	close(stop)
	wg.Wait()

	sort.Slice(lats, func(a, b int) bool { return lats[a] < lats[b] })
	pct := func(p float64) time.Duration {
		if len(lats) == 0 {
			return 0
		}
		return lats[int(float64(len(lats)-1)*p)]
	}
	rps := float64(total.Load()) / el.Seconds()
	fmt.Printf("requests=%d errors=%d rps=%.0f p50=%v p99=%v max=%v\n",
		total.Load(), errs.Load(), rps, pct(0.50), pct(0.99), pct(1.0))
	if total.Load() == 0 {
		os.Exit(1)
	}
}

func readResp(r *bufio.Reader) error {
	line, err := r.ReadSlice('\n')
	if err != nil {
		return err
	}
	if len(line) < 12 || line[9] != '2' {
		return fmt.Errorf("bad status: %q", line)
	}
	cl := -1
	for {
		h, err := r.ReadSlice('\n')
		if err != nil {
			return err
		}
		if len(h) <= 2 {
			break
		}
		if len(h) > 16 && (h[0] == 'C' || h[0] == 'c') && bytes.EqualFold(h[:15], []byte("content-length:")) {
			cl, _ = strconv.Atoi(string(bytes.TrimSpace(h[15:])))
		}
	}
	if cl < 0 {
		return fmt.Errorf("no content-length")
	}
	_, err = r.Discard(cl)
	return err
}
