// The three bench/run.rb endpoints in Bun (Bun.serve routes), with the same
// headers as the other servers (Server, Date, Content-Type, Content-Length:
// Bun adds Date and Content-Length). JSON is serialized per request.
// Bun runs JavaScript on one thread: this is one process on one core (Bun
// has no in-process multi-core HTTP server; SO_REUSEPORT clusters do not
// balance on macOS).
const PORT = Number(process.env.PORT || 3005);
const TEXT = { "Content-Type": "text/plain", Server: "Bun" };
const JSONH = { "Content-Type": "application/json", Server: "Bun" };

Bun.serve({
  port: PORT,
  hostname: "127.0.0.1",
  routes: {
    "/": () => new Response("Hello, World!", { headers: TEXT }),
    "/json": () => new Response(JSON.stringify({ message: "Hello, World!" }), { headers: JSONH }),
    "/users/:id": (req) => {
      const id = req.params.id;
      return new Response(JSON.stringify({ id, name: "User " + id }), { headers: JSONH });
    },
  },
  fetch() {
    return new Response("Not Found", { status: 404, headers: { Server: "Bun" } });
  },
});
