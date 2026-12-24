package main

import (
	"fmt"
	"os"
	"encoding/json"
	"net/http"
)

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		w.Write([]byte("Hello, World!"))
	})
	mux.HandleFunc("GET /json", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"message": "Hello, World!"})
	})
	mux.HandleFunc("GET /users/{id}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{"id": r.PathValue("id"), "name": "User " + r.PathValue("id")})
	})
	// PORTS=a-b (bench/scale_run.rb) listens on every port of the range.
	lo, hi := 3002, 3002
	if p := os.Getenv("PORTS"); p != "" {
		if n, _ := fmt.Sscanf(p, "%d-%d", &lo, &hi); n < 2 {
			hi = lo
		}
	}
	for p := lo + 1; p <= hi; p++ {
		go http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", p), mux)
	}
	http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", lo), mux)
}
