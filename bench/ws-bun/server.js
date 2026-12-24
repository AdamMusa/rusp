// Bun: Bun.serve's built-in WebSockets (uWebSockets, C++) with its native
// publish/subscribe.
const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 7313,
  fetch(req, srv) {
    const proto = (req.headers.get("sec-websocket-protocol") || "").includes("actioncable-v1-json");
    if (srv.upgrade(req, { headers: proto ? { "Sec-WebSocket-Protocol": "actioncable-v1-json" } : {} })) return;
    return new Response("not found", { status: 404 });
  },
  websocket: {
    open(ws) { ws.send('{"type":"welcome"}'); },
    message(ws, raw) {
      let m;
      try { m = JSON.parse(raw); } catch { return; }
      if (m.command === "subscribe") {
        ws.subscribe("bench");
        ws.send(JSON.stringify({ identifier: m.identifier, type: "confirm_subscription" }));
      } else if (m.command === "message") {
        let data;
        try { data = JSON.parse(m.data); } catch { return; }
        const out = JSON.stringify({ identifier: m.identifier, message: data });
        if (data.action === "echo") ws.send(out);
        else if (data.action === "broadcast") server.publish("bench", out);
      }
    },
  },
});
