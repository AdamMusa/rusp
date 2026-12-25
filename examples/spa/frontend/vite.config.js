// Rusp runs Vite (`rusp build`, `rusp server`) and adds what it needs on
// top of this file: base "/vite/", the manifest, the output directory and,
// in development, the dev server's port and origin. Nothing here is
// Rusp-specific.
import { defineConfig } from "vite"
import react from "@vitejs/plugin-react"

export default defineConfig({
  plugins: [react()],
  build: {
    rollupOptions: {
      // Two entries: the Inertia app (pages rendered by Rusp controllers)
      // and a plain single-page app (index.html, served under /app).
      input: ["src/inertia.jsx", "index.html"],
    },
  },
})
