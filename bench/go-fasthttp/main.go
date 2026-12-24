package main

import (
	"fmt"
	"os"
	"encoding/json"
	"strings"

	"github.com/valyala/fasthttp"
)

func main() {
	h := func(ctx *fasthttp.RequestCtx) {
		p := string(ctx.Path())
		switch {
		case p == "/":
			ctx.SetContentType("text/plain")
			ctx.WriteString("Hello, World!")
		case p == "/json":
			ctx.SetContentType("application/json")
			json.NewEncoder(ctx).Encode(map[string]string{"message": "Hello, World!"})
		case strings.HasPrefix(p, "/users/"):
			id := p[len("/users/"):]
			ctx.SetContentType("application/json")
			json.NewEncoder(ctx).Encode(map[string]any{"id": id, "name": "User " + id})
		default:
			ctx.SetStatusCode(404)
		}
	}
	// PORTS=a-b (bench/scale_run.rb) listens on every port of the range.
	lo, hi := 3003, 3003
	if p := os.Getenv("PORTS"); p != "" {
		if n, _ := fmt.Sscanf(p, "%d-%d", &lo, &hi); n < 2 {
			hi = lo
		}
	}
	for p := lo + 1; p <= hi; p++ {
		go fasthttp.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", p), h)
	}
	fasthttp.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", lo), h)
}
