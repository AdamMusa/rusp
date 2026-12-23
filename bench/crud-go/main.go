// CRUD API (bench/crud/SPEC.md) in Go: net/http (Go 1.22 method+path
// patterns) + database/sql with mattn/go-sqlite3 (cgo, bundled SQLite).
// Uses every core (GOMAXPROCS defaults to the core count). One sql.DB
// pool of 2×GOMAXPROCS read-write connections (WAL, synchronous=NORMAL,
// foreign keys, 5 s busy timeout, BEGIN IMMEDIATE for transactions);
// statements are prepared once and database/sql re-prepares them lazily
// on each pooled connection. Requests are decoded and responses encoded
// with encoding/json (structs in the spec's key order, HTML escaping off).
package main

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	_ "github.com/mattn/go-sqlite3"
)

type Author struct {
	ID   int64  `json:"id"`
	Name string `json:"name"`
}

type Article struct {
	ID        int64   `json:"id"`
	Title     string  `json:"title"`
	Body      *string `json:"body"`
	AuthorID  int64   `json:"author_id"`
	Published bool    `json:"published"`
	CreatedAt string  `json:"created_at"`
	UpdatedAt string  `json:"updated_at"`
	Author    Author  `json:"author"`
}

// The timestamps are read as text (CAST): go-sqlite3 would parse a
// "datetime" column into a time.Time and format it as RFC 3339.
const selectCols = `SELECT a.id, a.title, a.body, a.author_id, a.published,
 CAST(a.created_at AS TEXT), CAST(a.updated_at AS TEXT), u.name
 FROM articles a JOIN authors u ON u.id = a.author_id`

var (
	db                                                                  *sql.DB
	indexStmt, showStmt, authorStmt, insertStmt, updateStmt, deleteStmt *sql.Stmt
	bufs                                                                = sync.Pool{New: func() any { return new(bytes.Buffer) }}
)

type scanner interface{ Scan(...any) error }

func scanArticle(r scanner, a *Article) error {
	var body sql.NullString
	if err := r.Scan(&a.ID, &a.Title, &body, &a.AuthorID, &a.Published, &a.CreatedAt, &a.UpdatedAt, &a.Author.Name); err != nil {
		return err
	}
	a.Body = nil
	if body.Valid {
		s := body.String
		a.Body = &s
	}
	a.Author.ID = a.AuthorID
	return nil
}

func send(w http.ResponseWriter, status int, v any) {
	b := bufs.Get().(*bytes.Buffer)
	b.Reset()
	enc := json.NewEncoder(b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	out := b.Bytes()
	out = out[:len(out)-1] // Encode appends '\n'
	h := w.Header()
	h["Server"] = []string{"Go"}
	h["Content-Type"] = []string{"application/json; charset=utf-8"}
	h["Content-Length"] = []string{strconv.Itoa(len(out))}
	w.WriteHeader(status)
	w.Write(out)
	bufs.Put(b)
}

func notFound(w http.ResponseWriter) {
	w.Header()["Server"] = []string{"Go"}
	http.Error(w, "Not Found", http.StatusNotFound)
}

func now() string { return time.Now().UTC().Format("2006-01-02 15:04:05") }

func index(w http.ResponseWriter, r *http.Request) {
	page, err := strconv.Atoi(r.URL.Query().Get("page"))
	if err != nil || page < 1 {
		page = 1
	}
	rows, err := indexStmt.Query((page - 1) * 20)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	defer rows.Close()
	list := make([]Article, 0, 20)
	for rows.Next() {
		var a Article
		if err := scanArticle(rows, &a); err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		list = append(list, a)
	}
	send(w, 200, list)
}

func pathID(r *http.Request) (int64, bool) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	return id, err == nil
}

func find(id int64, a *Article) (bool, error) {
	err := scanArticle(showStmt.QueryRow(id), a)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

func show(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(r)
	if !ok {
		notFound(w)
		return
	}
	var a Article
	found, err := find(id, &a)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	if !found {
		notFound(w)
		return
	}
	send(w, 200, a)
}

// The permitted attributes of {"article": {...}}; nil = key absent.
type params struct {
	Title, Body, AuthorID, Published json.RawMessage
}

func decode(r *http.Request) (*params, bool) {
	var env struct {
		Article map[string]json.RawMessage `json:"article"`
	}
	if json.NewDecoder(r.Body).Decode(&env) != nil || env.Article == nil {
		return nil, false
	}
	m := env.Article
	return &params{m["title"], m["body"], m["author_id"], m["published"]}, true
}

// A record being validated: title/author_id may be null.
type draft struct {
	title     *string
	body      *string
	authorID  *int64
	published bool
}

// Applies the present keys; false if a value has the wrong type.
func (d *draft) apply(p *params) bool {
	if p.Title != nil && json.Unmarshal(p.Title, &d.title) != nil {
		return false
	}
	if p.Body != nil && json.Unmarshal(p.Body, &d.body) != nil {
		return false
	}
	if p.AuthorID != nil && json.Unmarshal(p.AuthorID, &d.authorID) != nil {
		return false
	}
	if p.Published != nil && json.Unmarshal(p.Published, &d.published) != nil {
		return false
	}
	return true
}

type errorsBody struct {
	Errors struct {
		Author []string `json:"author,omitempty"`
		Title  []string `json:"title,omitempty"`
	} `json:"errors"`
}

// Validates d; returns the author's name when valid, else the errors.
func (d *draft) validate() (string, *errorsBody, error) {
	e := &errorsBody{}
	var name string
	if d.authorID == nil {
		e.Errors.Author = []string{"must exist"}
	} else if err := authorStmt.QueryRow(*d.authorID).Scan(&name); errors.Is(err, sql.ErrNoRows) {
		e.Errors.Author = []string{"must exist"}
	} else if err != nil {
		return "", nil, err
	}
	if d.title == nil || strings.Trim(*d.title, " \t\n\r\f\v") == "" {
		e.Errors.Title = []string{"can't be blank"}
	} else if utf8.RuneCountInString(*d.title) > 200 {
		e.Errors.Title = []string{"is too long (maximum is 200 characters)"}
	}
	if e.Errors.Author != nil || e.Errors.Title != nil {
		return "", e, nil
	}
	return name, nil, nil
}

func create(w http.ResponseWriter, r *http.Request) {
	p, ok := decode(r)
	var d draft
	if !ok || !d.apply(p) {
		http.Error(w, "Bad Request", 400)
		return
	}
	name, verr, err := d.validate()
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	if verr != nil {
		send(w, 422, verr)
		return
	}
	ts := now()
	res, err := insertStmt.Exec(*d.title, d.body, *d.authorID, d.published, ts, ts)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	id, _ := res.LastInsertId()
	send(w, 201, Article{ID: id, Title: *d.title, Body: d.body, AuthorID: *d.authorID, Published: d.published,
		CreatedAt: ts, UpdatedAt: ts, Author: Author{*d.authorID, name}})
}

func update(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(r)
	if !ok {
		notFound(w)
		return
	}
	var a Article
	found, err := find(id, &a)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	if !found {
		notFound(w)
		return
	}
	p, ok := decode(r)
	d := draft{title: &a.Title, body: a.Body, authorID: &a.AuthorID, published: a.Published}
	if !ok || !d.apply(p) {
		http.Error(w, "Bad Request", 400)
		return
	}
	name, verr, err := d.validate()
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	if verr != nil {
		send(w, 422, verr)
		return
	}
	ts := now()
	if _, err := updateStmt.Exec(*d.title, d.body, *d.authorID, d.published, ts, id); err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	send(w, 200, Article{ID: id, Title: *d.title, Body: d.body, AuthorID: *d.authorID, Published: d.published,
		CreatedAt: a.CreatedAt, UpdatedAt: ts, Author: Author{*d.authorID, name}})
}

func destroy(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(r)
	if !ok {
		notFound(w)
		return
	}
	res, err := deleteStmt.Exec(id)
	if err != nil {
		http.Error(w, err.Error(), 500)
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		notFound(w)
		return
	}
	w.Header()["Server"] = []string{"Go"}
	w.WriteHeader(http.StatusNoContent)
}

func prepare(q string) *sql.Stmt {
	s, err := db.Prepare(q)
	if err != nil {
		log.Fatal(err)
	}
	return s
}

func main() {
	path := os.Getenv("CRUD_DB")
	if path == "" {
		path = "bench/crud/crud.sqlite3"
	}
	port := os.Getenv("PORT")
	if port == "" {
		port = "8702"
	}
	var err error
	db, err = sql.Open("sqlite3", "file:"+path+"?_journal_mode=WAL&_synchronous=NORMAL&_foreign_keys=1&_busy_timeout=5000&_txlock=immediate")
	if err != nil {
		log.Fatal(err)
	}
	n := runtime.GOMAXPROCS(0) * 2
	db.SetMaxOpenConns(n)
	db.SetMaxIdleConns(n)
	indexStmt = prepare(selectCols + " ORDER BY a.id DESC LIMIT 20 OFFSET ?")
	showStmt = prepare(selectCols + " WHERE a.id = ?")
	authorStmt = prepare("SELECT name FROM authors WHERE id = ?")
	insertStmt = prepare("INSERT INTO articles (title, body, author_id, published, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)")
	updateStmt = prepare("UPDATE articles SET title = ?, body = ?, author_id = ?, published = ?, updated_at = ? WHERE id = ?")
	deleteStmt = prepare("DELETE FROM articles WHERE id = ?")

	mux := http.NewServeMux()
	mux.HandleFunc("GET /articles", index)
	mux.HandleFunc("POST /articles", create)
	mux.HandleFunc("GET /articles/{id}", show)
	mux.HandleFunc("PATCH /articles/{id}", update)
	mux.HandleFunc("PUT /articles/{id}", update)
	mux.HandleFunc("DELETE /articles/{id}", destroy)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) { notFound(w) })
	log.Fatal(http.ListenAndServe("127.0.0.1:"+port, mux))
}
