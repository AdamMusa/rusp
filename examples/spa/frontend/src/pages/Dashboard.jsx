import { router, useForm } from "@inertiajs/react"
import Layout from "./Layout.jsx"

export default function Dashboard({ todos, stats }) {
  const form = useForm({ title: "" })
  const add = (e) => {
    e.preventDefault()
    form.post("/todos", { onSuccess: () => form.reset() })
  }
  return (
    <Layout>
      <h1>Dashboard</h1>
      <p>
        {todos.length} todos.{" "}
        <button onClick={() => router.reload({ only: ["stats"] })}>Refresh stats</button>{" "}
        {stats ? <span id="stats">served at {stats.at}</span> : null}
      </p>
      <ul>
        {todos.map((t) => (
          <li key={t.id}>
            {t.title}{" "}
            <button onClick={() => router.delete(`/todos/${t.id}`)}>remove</button>
          </li>
        ))}
      </ul>
      <form onSubmit={add}>
        <input value={form.data.title} onChange={(e) => form.setData("title", e.target.value)} placeholder="New todo" />
        {form.errors.title ? <p className="error">{form.errors.title}</p> : null}
        <button disabled={form.processing}>Add</button>
      </form>
    </Layout>
  )
}
