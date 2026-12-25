// A plain single-page app with client-side routes (/app, /app/todos,
// /app/about): Facet serves index.html for any of them (`spa "/app"` in
// config/routes.rb) and the JSON API under /api.
import { StrictMode, useEffect, useState } from "react"
import { createRoot } from "react-dom/client"
import "../app.css"

function navigate(path) {
  history.pushState({}, "", path)
  window.dispatchEvent(new PopStateEvent("popstate"))
}

function A({ to, children }) {
  return <a href={to} onClick={(e) => { e.preventDefault(); navigate(to) }}>{children}</a>
}

function Todos() {
  const [todos, setTodos] = useState(null)
  useEffect(() => {
    fetch("/api/todos", { headers: { Accept: "application/json" } })
      .then((r) => r.json())
      .then(setTodos)
  }, [])
  if (!todos) return <p>Loading...</p>
  return <ul>{todos.map((t) => <li key={t.id}>{t.title}</li>)}</ul>
}

function App() {
  const [path, setPath] = useState(location.pathname)
  useEffect(() => {
    const on = () => setPath(location.pathname)
    window.addEventListener("popstate", on)
    return () => window.removeEventListener("popstate", on)
  }, [])
  return (
    <div className="shell">
      <nav>
        <strong>SPA</strong>
        <A to="/app">Home</A>
        <A to="/app/todos">Todos</A>
        <A to="/app/about">About</A>
        <a href="/">Inertia pages</a>
      </nav>
      {path === "/app/todos" ? <Todos /> : path === "/app/about" ? <p>Client-side route: {path}</p> : <h1>Single-page app</h1>}
    </div>
  )
}

createRoot(document.getElementById("root")).render(<StrictMode><App /></StrictMode>)
