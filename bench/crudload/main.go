// crudload: the load generator of the CRUD benchmark (bench/crud/SPEC.md).
// HTTP/1.1 keep-alive connections, one request in flight on each, every
// request drawn from a fixed read/write mix with a per-connection
// deterministic random sequence:
//
//	60% GET /articles?page=N (N in 1..10)      200
//	25% GET /articles/:id (id in 1..10000)     200
//	10% POST /articles (valid JSON)            201
//	 4% PATCH /articles/:id (id in 1..10000)   200
//	 1% DELETE /articles/:id (one this connection created)  204
//
// Output (one line, parsed by bench/crud_run.rb):
//
//	requests=N errors=E rps=R p50=.. p99=.. max=.. wp50=.. wp99=.. created=C deleted=D index=.. show=.. create=.. update=.. delete=..
//
// wp50/wp99 are the latencies of writes alone. created/deleted count every
// successful create/delete, warm-up included (the harness checks the
// article count in the database against them).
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

const (
	opIndex = iota
	opShow
	opCreate
	opUpdate
	opDelete
	nOps
)

var opNames = [nOps]string{"index", "show", "create", "update", "delete"}
var opStatus = [nOps]int{200, 200, 201, 200, 204}

// Same 64-bit LCG as bench/page/seed.rb and bench/crud/seed.rb.
type lcg struct{ x uint64 }

func (r *lcg) next(n int) int {
	r.x = r.x*6364136223846793005 + 1442695040888963407
	return int((r.x >> 33) % uint64(n))
}

type sample struct {
	d  time.Duration
	op int
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8700", "host:port")
	conns := flag.Int("c", 64, "concurrent connections")
	dur := flag.Duration("d", 5*time.Second, "duration")
	warm := flag.Duration("w", 1*time.Second, "warm-up (not counted)")
	articles := flag.Int("articles", 10000, "seeded articles (show/update ids are 1..n)")
	authors := flag.Int("authors", 50, "seeded authors")
	pages := flag.Int("pages", 10, "index pages requested (1..n)")
	flag.Parse()

	var counting atomic.Bool
	var total, errs, created, deleted atomic.Int64
	var perOp [nOps]atomic.Int64
	var mu sync.Mutex
	var lats []sample
	var firstErr atomic.Value
	stop := make(chan struct{})
	var wg sync.WaitGroup

	// Every connection is opened before any request is sent (at most 128
	// dials in flight: macOS caps a listen backlog at kern.ipc.somaxconn,
	// 128, and a burst of 1,024 SYNs overflows it), so the measurement
	// starts with all of them established.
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
	lcap := 1 << 15
	if *conns > 64 {
		lcap = (1 << 21) / *conns
	}

	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(ci int) {
			defer wg.Done()
			rng := &lcg{x: uint64(ci)*0x9E3779B97F4A7C15 + 1}
			local := make([]sample, 0, lcap)
			defer func() { mu.Lock(); lats = append(lats, local...); mu.Unlock() }()
			var mine []int64 // ids this connection created and has not deleted
			n := 0
			c := first[ci]
			var r *bufio.Reader
			if c != nil {
				r = bufio.NewReaderSize(c, 64<<10)
			}
			var buf []byte
			for {
				select {
				case <-stop:
					if c != nil {
						c.Close()
					}
					return
				default:
				}
				if c == nil {
					var err error
					c, err = net.Dial("tcp", *addr)
					if err != nil {
						errs.Add(1)
						time.Sleep(10 * time.Millisecond)
						continue
					}
					r = bufio.NewReaderSize(c, 64<<10)
				}
				n++
				roll := rng.next(100)
				op := opIndex
				switch {
				case roll < 60:
					op = opIndex
				case roll < 85:
					op = opShow
				case roll < 95:
					op = opCreate
				case roll < 99:
					op = opUpdate
				default:
					op = opDelete
					if len(mine) == 0 {
						op = opCreate
					}
				}
				buf = buf[:0]
				var delID int64
				switch op {
				case opIndex:
					buf = append(buf, "GET /articles?page="...)
					buf = strconv.AppendInt(buf, int64(1+rng.next(*pages)), 10)
					buf = append(buf, " HTTP/1.1\r\nHost: localhost\r\nUser-Agent: crudload\r\nAccept: application/json\r\n\r\n"...)
				case opShow:
					buf = append(buf, "GET /articles/"...)
					buf = strconv.AppendInt(buf, int64(1+rng.next(*articles)), 10)
					buf = append(buf, " HTTP/1.1\r\nHost: localhost\r\nUser-Agent: crudload\r\nAccept: application/json\r\n\r\n"...)
				case opCreate:
					body := fmt.Sprintf(`{"article":{"title":"Load test %d-%d: \"fish\" & <chips> café","body":"Written by crudload on connection %d.\nIt has a newline, a tab\t, a quote \" and a backslash \\ in it, and some UTF-8: 日本語 🔥 — padding padding padding padding padding.","author_id":%d,"published":%t}}`,
						ci, n, ci, 1+rng.next(*authors), rng.next(2) == 0)
					buf = request(buf, "POST", "/articles", body)
				case opUpdate:
					id := 1 + rng.next(*articles)
					var body string
					if rng.next(4) == 0 {
						body = fmt.Sprintf(`{"article":{"title":"Updated %d-%d <again> & again","published":%t}}`, ci, n, rng.next(2) == 0)
					} else {
						body = fmt.Sprintf(`{"article":{"title":"Updated %d-%d <again> & again"}}`, ci, n)
					}
					buf = request(buf, "PATCH", "/articles/"+strconv.Itoa(id), body)
				case opDelete:
					delID = mine[len(mine)-1]
					buf = append(buf, "DELETE /articles/"...)
					buf = strconv.AppendInt(buf, delID, 10)
					buf = append(buf, " HTTP/1.1\r\nHost: localhost\r\nUser-Agent: crudload\r\nAccept: application/json\r\nContent-Length: 0\r\n\r\n"...)
				}
				t0 := time.Now()
				c.SetDeadline(t0.Add(10 * time.Second))
				if _, err := c.Write(buf); err != nil {
					errs.Add(1)
					c.Close()
					c = nil
					continue
				}
				status, body, err := readResp(r, op == opCreate)
				if err != nil {
					errs.Add(1)
					firstErr.CompareAndSwap(nil, fmt.Sprintf("%s: %v", opNames[op], err))
					c.Close()
					c = nil
					continue
				}
				if status != opStatus[op] {
					errs.Add(1)
					firstErr.CompareAndSwap(nil, fmt.Sprintf("%s: status %d, want %d: %.200s", opNames[op], status, opStatus[op], body))
					continue
				}
				switch op {
				case opCreate:
					created.Add(1)
					if id := firstID(body); id > 0 {
						mine = append(mine, id)
					} else {
						errs.Add(1)
						firstErr.CompareAndSwap(nil, fmt.Sprintf("create: no id in %.200s", body))
					}
				case opDelete:
					deleted.Add(1)
					mine = mine[:len(mine)-1]
				}
				if counting.Load() {
					total.Add(1)
					perOp[op].Add(1)
					if len(local) < cap(local) {
						local = append(local, sample{time.Since(t0), op})
					}
				}
			}
		}(i)
	}
	time.Sleep(*warm)
	counting.Store(true)
	start := time.Now()
	time.Sleep(*dur)
	counting.Store(false)
	el := time.Since(start)
	close(stop)
	wg.Wait()

	all := make([]time.Duration, 0, len(lats))
	var writes []time.Duration
	for _, s := range lats {
		all = append(all, s.d)
		if s.op >= opCreate {
			writes = append(writes, s.d)
		}
	}
	sort.Slice(all, func(a, b int) bool { return all[a] < all[b] })
	sort.Slice(writes, func(a, b int) bool { return writes[a] < writes[b] })
	pct := func(l []time.Duration, p float64) time.Duration {
		if len(l) == 0 {
			return 0
		}
		return l[int(float64(len(l)-1)*p)]
	}
	rps := float64(total.Load()) / el.Seconds()
	fmt.Printf("requests=%d errors=%d rps=%.0f p50=%v p99=%v max=%v wp50=%v wp99=%v created=%d deleted=%d",
		total.Load(), errs.Load(), rps, pct(all, .5), pct(all, .99), pct(all, 1), pct(writes, .5), pct(writes, .99),
		created.Load(), deleted.Load())
	for i := 0; i < nOps; i++ {
		fmt.Printf(" %s=%d", opNames[i], perOp[i].Load())
	}
	fmt.Println()
	if e := firstErr.Load(); e != nil {
		fmt.Fprintln(os.Stderr, "first error:", e)
	}
	if total.Load() == 0 {
		os.Exit(1)
	}
}

func request(b []byte, method, path, body string) []byte {
	b = append(b, method...)
	b = append(b, ' ')
	b = append(b, path...)
	b = append(b, " HTTP/1.1\r\nHost: localhost\r\nUser-Agent: crudload\r\nAccept: application/json\r\nContent-Type: application/json\r\nContent-Length: "...)
	b = strconv.AppendInt(b, int64(len(body)), 10)
	b = append(b, "\r\n\r\n"...)
	return append(b, body...)
}

// The first "id": value of a JSON body (the article's own id: it is the
// first key).
func firstID(body []byte) int64 {
	i := bytes.Index(body, []byte(`"id":`))
	if i < 0 {
		return 0
	}
	j := i + 5
	var v int64
	for j < len(body) && body[j] >= '0' && body[j] <= '9' {
		v = v*10 + int64(body[j]-'0')
		j++
	}
	return v
}

// Reads one response; the body is returned (copied) only when keep is
// set or the status is unexpected enough to be worth showing.
func readResp(r *bufio.Reader, keep bool) (int, []byte, error) {
	line, err := r.ReadSlice('\n')
	if err != nil {
		return 0, nil, err
	}
	if len(line) < 12 || !bytes.HasPrefix(line, []byte("HTTP/1.")) {
		return 0, nil, fmt.Errorf("bad status line: %q", line)
	}
	status, err := strconv.Atoi(string(line[9:12]))
	if err != nil {
		return 0, nil, fmt.Errorf("bad status line: %q", line)
	}
	cl := -1
	closing := false
	for {
		h, err := r.ReadSlice('\n')
		if err != nil {
			return 0, nil, err
		}
		if len(h) <= 2 {
			break
		}
		if len(h) > 16 && (h[0] == 'C' || h[0] == 'c') && bytes.EqualFold(h[:15], []byte("content-length:")) {
			cl, _ = strconv.Atoi(string(bytes.TrimSpace(h[15:])))
		} else if len(h) > 11 && (h[0] == 'C' || h[0] == 'c') && bytes.EqualFold(h[:11], []byte("connection:")) {
			closing = bytes.Contains(bytes.ToLower(h[11:]), []byte("close"))
		} else if len(h) > 18 && (h[0] == 'T' || h[0] == 't') && bytes.EqualFold(h[:18], []byte("transfer-encoding:")) {
			return 0, nil, fmt.Errorf("chunked response (status %d)", status)
		}
	}
	if status == 204 || status == 304 {
		cl = 0
	}
	if cl < 0 {
		return 0, nil, fmt.Errorf("no content-length (status %d)", status)
	}
	var body []byte
	if keep || (status >= 300 && cl < 4096) {
		body = make([]byte, cl)
		if _, err := ioReadFull(r, body); err != nil {
			return 0, nil, err
		}
	} else if _, err := r.Discard(cl); err != nil {
		return 0, nil, err
	}
	if closing {
		return status, body, fmt.Errorf("server closed the connection (Connection: close)")
	}
	return status, body, nil
}

func ioReadFull(r *bufio.Reader, b []byte) (int, error) {
	n := 0
	for n < len(b) {
		m, err := r.Read(b[n:])
		n += m
		if err != nil {
			return n, err
		}
	}
	return n, nil
}
