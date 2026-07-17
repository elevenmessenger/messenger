// 🤖 Session + fetch plumbing. The session (member bearer token + team private
// key) lives in localStorage, exactly like Eleven's lchat_session: the private
// key arrived via a link #fragment and never touches the server.

const SESSION_KEY = "jelly_session";

export function loadSession() {
  try {
    const s = JSON.parse(localStorage.getItem(SESSION_KEY));
    // priv may be "" for a token-only sign-in (server-key mode) — /api/boot
    // fills it in; app.js dies cleanly if it can't.
    if (s && s.token && typeof s.priv === "string") return s;
  } catch {}
  return null;
}

export function saveSession(s) {
  localStorage.setItem(SESSION_KEY, JSON.stringify(s));
}

export function clearSession() {
  localStorage.removeItem(SESSION_KEY);
}

let session = loadSession();
export function setSession(s) { session = s; }

async function call(method, path, body) {
  const opts = { method, headers: {} };
  if (session) opts.headers.Authorization = "Bearer " + session.token;
  if (body !== undefined) {
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(body);
  }
  const resp = await fetch(path, opts);
  if (resp.status === 401) throw new ApiError(401, "signed out");
  if (!resp.ok) throw new ApiError(resp.status, await resp.text());
  return resp.json();
}

export class ApiError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

export const api = {
  get: (path) => call("GET", path),
  post: (path, body) => call("POST", path, body ?? {}),
  del: (path) => call("DELETE", path),
  // Attachments come back as sealed bytes for client-side decryption.
  async bytes(path) {
    const resp = await fetch(path, { headers: { Authorization: "Bearer " + session.token } });
    if (!resp.ok) throw new ApiError(resp.status, "attachment fetch failed");
    return new Uint8Array(await resp.arrayBuffer());
  },
};
