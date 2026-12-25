import { Link, usePage } from "@inertiajs/react"

export default function Layout({ children }) {
  const page = usePage()
  const { appName, auth } = page.props
  const flash = page.flash // Facet sends notice/alert as the page's flash (Inertia 3)
  return (
    <div className="shell">
      <nav>
        <strong>{appName}</strong>
        <Link href="/">Home</Link>
        <Link href="/dashboard">Dashboard</Link>
        <a href="/app">SPA</a>
        {auth.user ? (
          <Link href="/logout" method="delete" as="button">Log out {auth.user.name}</Link>
        ) : (
          <Link href="/login">Log in</Link>
        )}
      </nav>
      {flash && flash.notice ? <p className="notice">{flash.notice}</p> : null}
      <main>{children}</main>
    </div>
  )
}
