You can now connect an outside service to a chat and let a bot act on it — the
first, experimental step toward things like registering a domain from a message.
Type `/connect dnsimple <your access token>` to link a DNSimple account: your
token is encrypted on your device before it's stored, so the server never sees
it. Then `/register <domain>` asks the bot in your chat to look the domain up and
tell you if it's free. When it acts, the bot only ever gets a short-lived,
sealed copy of your token — never the long-lived one — and nothing usable is
kept on the server. More services (and actually buying the domain, with a
confirm step) will follow.
