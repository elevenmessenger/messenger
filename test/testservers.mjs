// 🤖 testservers.mjs: a home server or a space for a browser test, on a spare
// port with a throwaway database. Used by the *.browser.mjs suites here and in
// home/test.
//
// Each server runs under a small shell that holds one end of a pipe to the
// test. When the test ends the pipe closes, and the shell stops the server and
// removes its folder. That happens however the test ends: done, crashed,
// stopped or killed. A `finally` in the test can't promise that, and servers it
// missed stayed running for hours.
import { spawn } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";

// $1 is the folder and the rest is the server's own command. A line on the pipe
// stops the server, and the next one starts it again. The end of the pipe is
// the end of the test. It's always `kill -9`: the data is thrown away, and a
// server that ignores a polite request would be left behind.
const KEEPER = `
trap : INT TERM HUP PIPE
dir=$1; shift
while :; do
  "$@" > /dev/null &
  read -r line; more=$?
  kill -9 $!; wait $!
  [ $more = 0 ] || break
  echo stopped
  read -r line || break
done
rm -rf "$dir"`;

const freePort = () => new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const { port } = s.address(); s.close(() => done(port)); });
});

// serve: run `bin` with what setup(port, dir) returns, { args, env }.
//   url      where it is. It may not be answering yet.
//   stop()   as if the machine lost power. The database stays.
//   start()  again after stop(), same address and database.
//   close()  for good. Resolves once the server and its folder are gone.
export async function serve(bin, setup) {
  const port = await freePort(), dir = mkdtempSync(path.join(tmpdir(), "eleven-test-"));
  const { args = [], env = {} } = setup(port, dir);
  const keeper = spawn("/bin/sh", ["-c", KEEPER, "sh", dir, bin, ...args], { stdio: ["pipe", "pipe", "ignore"], env: { ...process.env, ...env } });
  const gone = new Promise((done) => keeper.once("exit", done));
  return {
    url: `http://localhost:${port}`, dir,
    stop: () => new Promise((done) => { keeper.stdout.once("data", () => done()); keeper.stdin.write("stop\n"); }),
    start: () => { keeper.stdin.write("start\n"); },
    close: () => { keeper.stdin.end(); return gone; },
  };
}

export const startHome = (bin) => serve(bin, (port, dir) => ({
  args: ["-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", `http://localhost:${port}`],
}));

// home: the address of its home server, or none.
export const startSpace = (bin, { admin, home = "off" }) => serve(bin, (port, dir) => ({
  env: { ADDR: `127.0.0.1:${port}`, LCHAT_DB: path.join(dir, "space.db"), LCHAT_ADMIN_TOKEN: admin, LCHAT_HOME_ORIGIN: home },
}));
