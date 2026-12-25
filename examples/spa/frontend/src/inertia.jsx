// The Inertia app: Facet controllers pick the page (`render inertia:
// "Dashboard", props: {...}`), React renders it. Routing, sessions,
// validation and auth stay on the server.
import { createInertiaApp } from "@inertiajs/react"
import { createRoot } from "react-dom/client"
import "./app.css"

const pages = import.meta.glob("./pages/**/*.jsx", { eager: true })

createInertiaApp({
  resolve: (name) => {
    const page = pages[`./pages/${name}.jsx`]
    if (!page) throw new Error(`Unknown page ${name}`)
    return page
  },
  setup({ el, App, props }) {
    createRoot(el).render(<App {...props} />)
  },
})
