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

	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			local := make([]time.Duration, 0, 1<<14)
			defer func() { mu.Lock(); lats = append(lats, local...); mu.Unlock() }()
			for {
				select {
				case <-stop:
					return
				default:
				}
				c, err := net.Dial("tcp", *addr)
				if err != nil {
					errs.Add(1)
					time.Sleep(10 * time.Millisecond)
					continue
				}
				r := bufio.NewReaderSize(c, 64<<10)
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
		}()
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
