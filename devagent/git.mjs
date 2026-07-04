// Thin process helpers. Every external command the dev agent runs itself (git,
// gh, miren, deploy-instance.sh) goes through sh() so it's bounded by a timeout
// and its output can be streamed to the logs. The coding *agent's* own tool calls
// are handled by the Agent SDK, not here — this is only the orchestrator's shell.
import { execFile } from "node:child_process";

export function sh(cmd, args, { cwd, env, timeoutMs = 5 * 60 * 1000, onLine } = {}) {
  return new Promise((resolve, reject) => {
    const child = execFile(
      cmd,
      args,
      { cwd, env: env || process.env, timeout: timeoutMs, maxBuffer: 64 * 1024 * 1024 },
      (err, stdout, stderr) => {
        if (err) {
          err.stdout = stdout;
          err.stderr = stderr;
          err.message = `${cmd} ${args.join(" ")}: ${(stderr || err.message || "").toString().trim().slice(0, 500)}`;
          return reject(err);
        }
        resolve({ stdout: stdout || "", stderr: stderr || "" });
      }
    );
    if (onLine && child.stdout && child.stderr) {
      const pipe = (s) => s.on("data", (d) => String(d).split(/\r?\n/).filter(Boolean).forEach(onLine));
      pipe(child.stdout);
      pipe(child.stderr);
    }
  });
}

export const git = (repo, args, opts) => sh("git", ["-C", repo, ...args], opts);
