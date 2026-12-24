// Bun: Bun.serve's built-in WebSockets (uWebSockets, C++) with its native
// publish/subscribe. The topic is the subscription identifier (one for
// bench/ws_run.rb; one per room for bench/scale_run.rb). PORTS=a-b starts
// one server per port; a broadcast is published on each of them (a
// server's topics are its own).
const [lo, hi] = (process.env.PORTS || "7313").split("-").map(Number);
const servers = [];
const handlers = {
  open(ws) { ws.send('{"type":"welcome"}'); },
  message(ws, raw) {
    let m;
    try { m = JSON.parse(raw); } catch { return; }
    if (m.command === "subscribe") {
      ws.subscribe(m.identifier);
      ws.send(JSON.stringify({ identifier: m.identifier, type: "confirm_subscription" }));
    } else if (m.command === "message") {
      let data;
      try { data = JSON.parse(m.data); } catch { return; }
      const out = JSON.stringify({ identifier: m.identifier, message: data });
      if (data.action === "echo") ws.send(out);
      else if (data.action === "broadcast") for (const s of servers) s.publish(m.identifier, out);
    }
  },
};
for (let port = lo; port <= (hi || lo); port++) {
  servers.push(Bun.serve({
    hostname: "127.0.0.1",
    port,
    fetch(req, srv) {
      const proto = (req.headers.get("sec-websocket-protocol") || "").includes("actioncable-v1-json");
      if (srv.upgrade(req, { headers: proto ? { "Sec-WebSocket-Protocol": "actioncable-v1-json" } : {} })) return;
      return new Response("not found", { status: 404 });
    },
    websocket: handlers,
  }));
}
