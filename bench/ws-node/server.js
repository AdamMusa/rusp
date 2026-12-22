// Node: the `ws` package, broadcast by iterating subscribers.
const { WebSocketServer } = require("ws");
const subs = new Set();
const wss = new WebSocketServer({ host: "127.0.0.1", port: 7314, path: "/cable",
  handleProtocols: (p) => (p.has("actioncable-v1-json") ? "actioncable-v1-json" : false) });
wss.on("connection", (ws) => {
  ws.send('{"type":"welcome"}');
  ws.on("message", (raw) => {
    let m;
    try { m = JSON.parse(raw); } catch { return; }
    if (m.command === "subscribe") {
      subs.add(ws);
      ws.send(JSON.stringify({ identifier: m.identifier, type: "confirm_subscription" }));
    } else if (m.command === "message") {
      let data;
      try { data = JSON.parse(m.data); } catch { return; }
      const out = JSON.stringify({ identifier: m.identifier, message: data });
      if (data.action === "echo") ws.send(out);
      else if (data.action === "broadcast") for (const s of subs) s.send(out);
    }
  });
  ws.on("close", () => subs.delete(ws));
});
