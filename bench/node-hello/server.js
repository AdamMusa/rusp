// Node: the plain `http` module, the same "/" endpoint as bench/run.rb's
// servers (text "Hello, World!"). One process, one JavaScript thread.
// PORTS=a-b (bench/scale_run.rb) listens on every port of the range.
const http = require("http");
const [lo, hi] = (process.env.PORTS || process.env.PORT || "3007").split("-").map(Number);
const handler = (req, res) => {
  if (req.url === "/") {
    res.writeHead(200, { "Content-Type": "text/plain", "Content-Length": 13, Server: "Node" });
    res.end("Hello, World!");
  } else {
    res.writeHead(404, { "Content-Length": 0 });
    res.end();
  }
};
for (let port = lo; port <= (hi || lo); port++) {
  const s = http.createServer(handler);
  s.keepAliveTimeout = 0; // keep-alive connections stay open (the other servers do not time them out within a step)
  s.headersTimeout = 0;
  s.requestTimeout = 0;
  s.listen(port, "127.0.0.1", 8192);
}
