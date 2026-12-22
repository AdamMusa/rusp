// One Bun process per core on the same port (SO_REUSEPORT through Bun.serve's
// reusePort). The kernel balances connections across them on Linux only; on
// macOS one process receives every connection, so bench/page_run.rb runs
// this configuration on Linux only.
import { availableParallelism } from "node:os";

const n = Number(process.env.BUN_PROCS || availableParallelism());
const kids = [];
for (let i = 0; i < n; i++) {
  kids.push(Bun.spawn([process.execPath, import.meta.dir + "/server.js"], {
    env: { ...process.env, REUSE_PORT: "1" },
    stdout: "inherit",
    stderr: "inherit",
  }));
}
const stop = () => { for (const k of kids) k.kill(); process.exit(0); };
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
await Promise.all(kids.map((k) => k.exited));
