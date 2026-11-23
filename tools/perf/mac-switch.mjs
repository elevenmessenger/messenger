#!/usr/bin/env node
// 🤖 mac-switch — `./tools/dev test macswitch`: does switching chats in the
// REAL Mac app move anything on screen?
//
// The feed tests (./tools/dev test macfeed) mount NativeFeedView over a fake
// model, which never fetches, decrypts, reconciles or re-publishes. This one
// mounts the real NativeChatView — sidebar, header, switch cover, ThreadStore,
// ChatFeedModel, socket — against a throwaway local server seeded through the
// real protocol (bench-space.mjs: long chats with links and photos), steps
// through the chats the way ⌘] does, and reads the feed table's own hop
// recorder (FeedTableView.swift): any movement the reader didn't ask for,
// with what caused it.
//
// Usage:  node tools/perf/mac-switch.mjs [--bin ./lchat] [--threads 4] [--messages 200]
// The test itself is ios/LChatMacFeedTests/RealSwitchTests.swift; it skips
// unless this script hands it a space.

import { spawnSync } from "node:child_process";
import { rmSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ADMIN, startServer, seedSpace } from "./bench-space.mjs";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const args = process.argv.slice(2);
const opt = (name, def) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : def;
};
const BIN = path.resolve(opt("bin", path.join(ROOT, "lchat")));

const { base, proc, dir } = await startServer(BIN);
let status = 1;
try {
  console.error(`mac switch: seeding a space on ${base}…`);
  const { cass } = await seedSpace(base, { members: 8, threads: +opt("threads", 4), messages: +opt("messages", 200) });
  // A SavedInstance, as the app's own sign-in would have stored it
  // (ios/LChatCore Models.swift). A throwaway identity on a throwaway server.
  const space = {
    origin: base,
    deviceToken: cass.token,
    screenName: cass.name,
    userPub: cass.publicKey,
    userPriv: cass.privateKey,
    myUserId: cass.userId,
    groupName: "Perf bench",
  };
  const r = spawnSync("node", [path.join(ROOT, "tools/dev"), "test", "macfeed", "RealSwitchTests"], {
    stdio: "inherit",
    // xcodebuild hands TEST_RUNNER_-prefixed variables to the test host, minus the prefix.
    env: { ...process.env, TEST_RUNNER_LCHAT_SWITCH_SPACE: JSON.stringify(space), TEST_RUNNER_LCHAT_SWITCH_ADMIN: ADMIN },
  });
  status = r.status ?? 1;
} finally {
  proc.kill();
  rmSync(dir, { recursive: true, force: true });
}
process.exit(status);
