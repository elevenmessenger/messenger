🤖 The public status site now shows, for every server in the fleet, whether SSH
is locked down — at status.elevenmessenger.com/hardening.html. Each machine
reports on itself: is its firewall keeping remote logins to the private admin
tunnel rather than the open internet, is root login off, are automatic security
updates running. Boxes are also checked from the outside, so a server that left
its SSH door open to the world is impossible to miss — it sorts straight to the
top. Anything the check can't read is flagged loudly rather than assumed safe.
Like the access ledger, this is transparency, not a lock: it holds the fleet to
its own hardening bar in the open, right down at the machines your messages
pass through.
