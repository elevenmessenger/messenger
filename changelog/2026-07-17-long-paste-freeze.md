🤖 Pasting or receiving a very long unbroken string — a key, a hash, a log
line — no longer freezes the web app for seconds every time that message
renders. Link detection now skips over such runs instantly instead of
re-scanning them from every character.
