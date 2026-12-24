// Node: the `ws` package, broadcast by iterating subscribers. Subscribers
// are grouped by subscription identifier (one group for bench/ws_run.rb,
// one per room for bench/scale_run.rb); PORTS=a-b listens on each port.
const { WebSocketServer } = require("ws");
const topics = new Map();
const [lo, hi] = (process.env.PORTS || "7314").split("-").map(Number);
for (let port = lo; port <= (hi || lo); port++) {
  const wss = new WebSocketServer({ host: "127.0.0.1", port, path: "/cable",
    handleProtocols: (p) => (p.has("actioncable-v1-json") ? "actioncable-v1-json" : false) });
  wss.on("connection", (ws) => {
    let topic = null;
    ws.send('{"type":"welcome"}');
    ws.on("message", (raw) => {
      let m;
      try { m = JSON.parse(raw); } catch { return; }
      if (m.command === "subscribe") {
        if (topic === null) {
          topic = m.identifier;
          let set = topics.get(topic);
          if (!set) topics.set(topic, (set = new Set()));
          set.add(ws);
        }
        ws.send(JSON.stringify({ identifier: m.identifier, type: "confirm_subscription" }));
      } else if (m.command === "message") {
        let data;
        try { data = JSON.parse(m.data); } catch { return; }
        const out = JSON.stringify({ identifier: m.identifier, message: data });
        if (data.action === "echo") ws.send(out);
        else if (data.action === "broadcast") { const set = topics.get(m.identifier); if (set) for (const s of set) s.send(out); }
      }
    });
    ws.on("close", () => {
      const set = topic !== null && topics.get(topic);
      if (set) { set.delete(ws); if (set.size === 0) topics.delete(topic); }
    });
  });
}
