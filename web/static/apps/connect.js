// Connected services (prototype) — docs/connected-services.md.
//
// Two slash-commands that ride the mini-app command framework but delegate the
// privileged crypto to the host (ctx.host.connected), since an app can't touch
// the session keypair, roster, or fetch:
//   /connect <service> <token>  — store a credential, client-encrypted and sealed
//                                 to you; the server only ever holds ciphertext.
//   /register <domain>          — ask the chat's bot to act with it, via a
//                                 short-lived grant sealed to that bot. Your
//                                 long-lived token never reaches the bot or server.
// Both answer in place (ctx.reply); the bot's result lands in your chat with it.
import { defineApp } from "../apps.js";

// Services we know how to connect. DNSimple is the worked example; each entry is
// a paste-a-scoped-token flow (no OAuth broker needed — see the design note).
const SERVICES = ["dnsimple"];

const unavailable = (ctx) => ctx.reply({ text: "Connecting services isn't available here yet." });

export const app = defineApp({
  name: "connect",
  title: "Connected services",
  glyph: "🔌",
  scope: "personal", // gets its own thread; here it just hosts the two commands
  initialState: () => ({}),
  events: {},
  commands: {
    "/connect": {
      desc: "Connect a third-party service",
      args: "<service> <token>",
      run: async (args, ctx) => {
        if (!ctx.host || !ctx.host.connected) return unavailable(ctx);
        const sp = args.indexOf(" ");
        const service = (sp === -1 ? args : args.slice(0, sp)).trim().toLowerCase();
        const token = sp === -1 ? "" : args.slice(sp + 1).trim();
        if (!SERVICES.includes(service))
          return ctx.reply({ text: `I can connect: ${SERVICES.join(", ")}. Try /connect dnsimple <token>.` });
        if (!token) return ctx.reply({ text: `Paste your ${service} access token: /connect ${service} <token>` });
        const res = await ctx.host.connected.store(service, token);
        ctx.reply({
          text: res.ok
            ? `Connected ${service}. Your token is encrypted to you — the server can't read it. Try /register <domain>.`
            : `Couldn't connect ${service}: ${res.error}`,
        });
      },
    },
    // NOTE: `/list` is a generic verb. Until the context-scoped command resolver
    // lands (docs/connected-services.md § Command namespacing), it's registered
    // globally and DNSimple owns it because nothing else claims it. The follow-up
    // makes it resolve to the app you're in, with `/dnsimple list` as the alias.
    "/list": {
      desc: "List your domains from your connected registrar",
      args: "",
      run: async (_args, ctx) => {
        if (!ctx.host || !ctx.host.connected) return unavailable(ctx);
        const res = await ctx.host.connected.request("dnsimple", "list");
        ctx.reply({
          text: res.ok
            ? `Asked ${res.bot} for your domains — the list will land in your chat with them.`
            : `Can't do that: ${res.error}`,
        });
      },
    },
  },
});
