package main

import (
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
	fasthttp.ListenAndServe("127.0.0.1:3003", h)
}
