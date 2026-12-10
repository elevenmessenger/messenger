// 🤖 Package messenger is one space's chat server: the HTTP API, the
// WebSocket hub, the SQLite store and the background sweeps (scheduled
// messages, presence, checkpoints, the usage report). Run starts it; the
// `lchat` command runs it whenever its first argument isn't a subcommand.
//
// The end-to-end encryption rule shapes everything here: the server stores
// and relays ciphertext plus key material it cannot open, and never sees
// message text, names or file bytes (AGENTS.md; README.md § How the encryption works).
// The browser app it serves is embedded by the root package (lchat.Web).
package messenger
