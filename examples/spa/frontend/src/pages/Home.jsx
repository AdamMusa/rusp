import Layout from "./Layout.jsx"

export default function Home({ message, now }) {
  return (
    <Layout>
      <h1 id="home-title">{message}</h1>
      <p>Rendered by React; the props came from HomeController at {now}.</p>
    </Layout>
  )
}
