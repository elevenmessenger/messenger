// The shell's shared mutable state — the seven bindings every part of the chat
// page reads (docs/shell-modules.md § The shellstate seam). This module OWNS
// them; everyone else imports them under these same names. ES-module live
// bindings make reads and property mutations (threadKeys[id] = k) work
// unchanged — only reassigning a WHOLE binding needs its setter, which is all
// the setters are: assignment, no logic. Shared *behaviour* does not belong
// here; helpers keep moving into their own modules.

export const embed = window.__lchatEmbed || null; // native-webview embed config, or null in a browser
// Feature gates the server stamps into the page as meta tags ("0" = off).
const gateMeta = (name) => ((document.querySelector(`meta[name="${name}"]`) || {}).content || "") !== "0";
export const ENABLE_AI = gateMeta("enable-ai");
export const ENABLE_BOTS = gateMeta("enable-bots");
export const ENABLE_APPS = gateMeta("enable-apps");
export let session = null; // { token, name } — set at boot (embed or localStorage)
export let roster = []; // [{user_id, label, public_key}]
export let myUserId = "";
export let threads = []; // server Thread objects (id, kind, name_blob, members, wrapped)
export let threadKeys = {}; // thread id -> CryptoKey
export let activeId = null; // the open thread's id, or null
export let ws = null; // the live WebSocket, or null between connects
export let nicknames = {}; // uid -> the name I call them (per-viewer names, #577)
export let threadName = {}; // thread id -> decrypted display name
export let instanceKey = null; // the all-members AES key (profile photos), or null until granted
export let instanceKeyB64 = null;
export let threadKeyB64 = {}; // thread id -> raw key (base64url), to wrap for new members
export let unread = {}; // thread id -> bool
export let hidden = {}; // thread id -> bool: closed (hidden from the list), synced from the server
export let dmClosed = {}; // thread id -> bool: DM ended by either party (server-enforced)

export function setSession(v) { session = v; }
export function setRoster(v) { roster = v; }
export function setMyUserId(v) { myUserId = v; }
export function setThreads(v) { threads = v; }
export function setThreadKeys(v) { threadKeys = v; }
export function setActiveId(v) { activeId = v; }
export function setWs(v) { ws = v; }
export function setNicknames(v) { nicknames = v; }
export function setThreadName(v) { threadName = v; }
export function setInstanceKey(key, b64) { instanceKey = key; instanceKeyB64 = b64; }
