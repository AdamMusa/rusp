import { useForm } from "@inertiajs/react"
import Layout from "./Layout.jsx"

export default function Login() {
  const form = useForm({ name: "", password: "" })
  const submit = (e) => {
    e.preventDefault()
    form.post("/login")
  }
  return (
    <Layout>
      <h1>Log in</h1>
      <form onSubmit={submit}>
        <label>Name <input value={form.data.name} onChange={(e) => form.setData("name", e.target.value)} /></label>
        {form.errors.name ? <p className="error">{form.errors.name}</p> : null}
        <label>Password <input type="password" value={form.data.password} onChange={(e) => form.setData("password", e.target.value)} /></label>
        {form.errors.password ? <p className="error">{form.errors.password}</p> : null}
        <button disabled={form.processing}>Log in</button>
      </form>
    </Layout>
  )
}
