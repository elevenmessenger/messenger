🤖 You can now connect an outside service to a chat and let a bot act on it — the
first, experimental step toward things like managing domains from a message.
Type `/connect dnsimple <your access token>` to link a DNSimple account: your
token is encrypted on your device before it's stored, so the server never sees
it. Then `/list` asks the bot in your chat to fetch your domains and post them
back. When it acts, the bot only ever gets a short-lived, sealed copy of your
token — never the long-lived one — and nothing usable is kept on the server.
More services, more commands, and a "buy this domain" step (with a confirm) will
follow.
