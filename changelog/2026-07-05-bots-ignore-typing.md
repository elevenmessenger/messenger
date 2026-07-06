🤖 Bots now wait for you to actually send. In a one-on-one chat with Eleven (or any
bot), the little "…is typing" indicator was being mistaken for a message, so the
bot would sometimes fire off a reply before you'd finished your thought. Fixed:
typing is presence, not a message, and bots ignore it — they only respond once you
hit send.
