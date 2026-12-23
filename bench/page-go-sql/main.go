// Room page (bench/page/SPEC.md) against PostgreSQL or MySQL in Go:
// net/http + database/sql with jackc/pgx (stdlib) or go-sql-driver/mysql.
// PAGE_DATABASE_URL: postgres://... or mysql://user:pass@host:port/db; a
// pool of PAGE_POOL connections (default one per core). Prepared
// statements are created once and database/sql re-prepares them lazily on
// each pooled connection; rows are read as sql.RawBytes and rendered as
// in bench/page-go (byte for byte).
package main

import (
	"database/sql"
	"log"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"

	"net/url"

	"github.com/go-sql-driver/mysql"
	_ "github.com/jackc/pgx/v5/stdlib"
)

var (
	roomStmt, msgsStmt *sql.Stmt
	bufs               = sync.Pool{New: func() any { b := make([]byte, 0, 32<<10); return &b }}
)

const msgsSQL = `SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id
 WHERE m.room_id = $1 ORDER BY m.created_at DESC, m.id DESC LIMIT 40`

// HTML escape exactly as SPEC.md: & < > " '. (html.EscapeString writes &#34; for ".)
func appendHTML(b []byte, s []byte) []byte {
	run := 0
	for i, c := range s {
		var rep string
		switch c {
		case '&':
			rep = "&amp;"
		case '<':
			rep = "&lt;"
		case '>':
			rep = "&gt;"
		case '"':
			rep = "&quot;"
		case '\'':
			rep = "&#39;"
		default:
			continue
		}
		b = append(b, s[run:i]...)
		b = append(b, rep...)
		run = i + 1
	}
	return append(b, s[run:]...)
}

// JSON string per SPEC.md (no HTML escaping, raw UTF-8).
func appendJSONString(b []byte, s []byte) []byte {
	b = append(b, '"')
	run := 0
	for i, c := range s {
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		b = append(b, s[run:i]...)
		switch c {
		case '"':
			b = append(b, '\\', '"')
		case '\\':
			b = append(b, '\\', '\\')
		case '\n':
			b = append(b, '\\', 'n')
		case '\r':
			b = append(b, '\\', 'r')
		case '\t':
			b = append(b, '\\', 't')
		case '\b':
			b = append(b, '\\', 'b')
		case '\f':
			b = append(b, '\\', 'f')
		default:
			const hex = "0123456789abcdef"
			b = append(b, '\\', 'u', '0', '0', hex[c>>4], hex[c&15])
		}
		run = i + 1
	}
	b = append(b, s[run:]...)
	return append(b, '"')
}

func send(w http.ResponseWriter, ctype string, body []byte) {
	h := w.Header()
	h["Server"] = []string{"Go"}
	h["Content-Type"] = []string{ctype}
	h["Content-Length"] = []string{strconv.Itoa(len(body))}
	w.Write(body)
}

func room(w http.ResponseWriter, r *http.Request) {
	path := r.PathValue("id")
	json := false
	if p, ok := strings.CutSuffix(path, "/messages.json"); ok {
		path, json = p, true
	} else if strings.Contains(path, "/") {
		http.NotFound(w, r)
		return
	}
	rid, err := strconv.ParseInt(path, 10, 64)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	var roomName []byte
	var roomID int64
	if err := roomStmt.QueryRow(rid).Scan(&roomID, &roomName); err != nil {
		http.NotFound(w, r)
		return
	}
	rows, err := msgsStmt.Query(rid)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	defer rows.Close()
	bp := bufs.Get().(*[]byte)
	b := (*bp)[:0]
	var id, uid int64
	var name, body, at sql.RawBytes
	if json {
		b = append(b, '[')
		first := true
		for rows.Next() {
			if err := rows.Scan(&id, &uid, &name, &body, &at); err != nil {
				http.Error(w, err.Error(), 500)
				return
			}
			if !first {
				b = append(b, ',')
			}
			first = false
			b = append(b, `{"id":`...)
			b = strconv.AppendInt(b, id, 10)
			b = append(b, `,"body":`...)
			b = appendJSONString(b, body)
			b = append(b, `,"created_at":`...)
			b = appendJSONString(b, at)
			b = append(b, `,"user":{"id":`...)
			b = strconv.AppendInt(b, uid, 10)
			b = append(b, `,"name":`...)
			b = appendJSONString(b, name)
			b = append(b, "}}"...)
		}
		b = append(b, ']')
		send(w, "application/json; charset=utf-8", b)
	} else {
		rn := appendHTML(make([]byte, 0, 64), roomName)
		ridS := strconv.FormatInt(roomID, 10)
		b = append(b, "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"+
			"<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>"...)
		b = append(b, rn...)
		b = append(b, " | Campfire</title>\n<link rel=\"stylesheet\" href=\"/assets/campfire.css\">\n"+
			"<script src=\"/assets/campfire.js\" defer></script>\n</head>\n<body>\n<header class=\"room-header\">\n<h1>"...)
		b = append(b, rn...)
		b = append(b, "</h1>\n<nav><a href=\"/rooms\">All rooms</a> <a href=\"/rooms/"...)
		b = append(b, ridS...)
		b = append(b, "/settings\">Settings</a></nav>\n</header>\n<main id=\"messages\" class=\"messages\" data-room-id=\""...)
		b = append(b, ridS...)
		b = append(b, "\">\n"...)
		for rows.Next() {
			if err := rows.Scan(&id, &uid, &name, &body, &at); err != nil {
				http.Error(w, err.Error(), 500)
				return
			}
			b = append(b, "<article class=\"message\" id=\"message_"...)
			b = strconv.AppendInt(b, id, 10)
			b = append(b, "\" data-user-id=\""...)
			b = strconv.AppendInt(b, uid, 10)
			b = append(b, "\">\n<div class=\"message__meta\"><strong class=\"message__author\">"...)
			b = appendHTML(b, name)
			b = append(b, "</strong> <a class=\"message__time\" href=\"/rooms/"...)
			b = append(b, ridS...)
			b = append(b, "/messages/"...)
			b = strconv.AppendInt(b, id, 10)
			b = append(b, "\"><time datetime=\""...)
			b = append(b, at...)
			b = append(b, "\">"...)
			if len(at) >= 16 {
				b = append(b, at[11:16]...)
			}
			b = append(b, "</time></a></div>\n<div class=\"message__body\">"...)
			b = appendHTML(b, body)
			b = append(b, "</div>\n</article>\n"...)
		}
		b = append(b, "</main>\n<form class=\"composer\" action=\"/rooms/"...)
		b = append(b, ridS...)
		b = append(b, "/messages\" method=\"post\">\n<textarea name=\"message[body]\" placeholder=\"Message "...)
		b = append(b, rn...)
		b = append(b, "\" rows=\"1\"></textarea>\n<button type=\"submit\">Send</button>\n</form>\n</body>\n</html>\n"...)
		send(w, "text/html; charset=utf-8", b)
	}
	*bp = b
	bufs.Put(bp)
}

func main() {
	dbURL := os.Getenv("PAGE_DATABASE_URL")
	port := os.Getenv("PORT")
	if port == "" {
		port = "8612"
	}
	var db *sql.DB
	var err error
	roomSQL, mSQL := "SELECT id, name FROM rooms WHERE id = $1", msgsSQL
	if strings.HasPrefix(dbURL, "mysql") {
		u, perr := url.Parse(dbURL)
		if perr != nil {
			log.Fatal(perr)
		}
		cfg := mysql.NewConfig()
		cfg.User = u.User.Username()
		cfg.Passwd, _ = u.User.Password()
		cfg.Net = "tcp"
		cfg.Addr = u.Host
		cfg.DBName = strings.TrimPrefix(u.Path, "/")
		db, err = sql.Open("mysql", cfg.FormatDSN())
		roomSQL = strings.ReplaceAll(roomSQL, "$1", "?")
		mSQL = strings.ReplaceAll(mSQL, "$1", "?")
	} else {
		db, err = sql.Open("pgx", dbURL)
	}
	if err != nil {
		log.Fatal(err)
	}
	n := runtime.GOMAXPROCS(0)
	if v, e := strconv.Atoi(os.Getenv("PAGE_POOL")); e == nil && v > 0 {
		n = v
	}
	db.SetMaxOpenConns(n)
	db.SetMaxIdleConns(n)
	if roomStmt, err = db.Prepare(roomSQL); err != nil {
		log.Fatal(err)
	}
	if msgsStmt, err = db.Prepare(mSQL); err != nil {
		log.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /rooms/{id...}", room)
	log.Fatal(http.ListenAndServe("127.0.0.1:"+port, mux))
}
